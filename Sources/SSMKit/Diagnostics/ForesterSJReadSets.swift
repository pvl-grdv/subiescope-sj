import Foundation

/// Reviewed Mode 22 Data Monitor items on one identified Forester SJ module.
public struct ForesterSJReadSet: Identifiable, Sendable {
    public let family: String
    public let title: String
    public let target: SSM4IdentificationTarget
    public let reads: [SSM4FactoryRead]
    let ecuIndex: Int

    public var id: String { family }

    public func identifiedECU(from result: SSM4IdentificationResult) -> [UInt8]? {
        guard case .identified(let bytes, let selection?) = result, bytes.count == 3,
              let fresh = target.select(ssmID: bytes), fresh.candidates == selection.candidates,
              fresh.candidates.contains(ecuIndex) else { return nil }
        if fresh.candidates == [ecuIndex] { return bytes }

        // Two meter connect variants have identical factory masks and share the
        // same Data Monitor and DTC tables. The selector already checked table
        // equivalence; require a positive match for the chosen meter variant too.
        guard family == "12440", let selected = target.candidates.first(where: { $0.index == ecuIndex }) else { return nil }
        let expected = selected.patterns.filter { $0.matches(bytes) }
        guard expected.count == 1, let pattern = expected.first else { return nil }
        let matches = target.candidates.filter { fresh.candidates.contains($0.index) }
            .flatMap(\.patterns).filter { $0.matches(bytes) }
        return matches.allSatisfy { $0.mask == pattern.mask && $0.value == pattern.value } ? bytes : nil
    }
}

extension SSM4ReferenceCatalog {
    /// The supported plans depend on the local regional DTM and route tables.
    public var foresterSJReadSets: [ForesterSJReadSet] {
        guard profile == "NA-Forester-17MY" else { return [] }
        let targets = identificationTargets
        let comparisons = foresterSJComparisons
        return ForesterSJReadSetPlan.all.compactMap { plan in
            guard let target = targets.first(where: { $0.endpoint == plan.endpoint }) else { return nil }
            let indices = target.candidateIndices.filter { index in
                let ecu = ecus[index]
                return ecu.id == plan.family && ecu.route?.componentID == plan.component &&
                    ecu.route?.parameterID == "101" && ecu.sourceTables?["DataMonitorDb"] == "\(plan.family)_DTM.xml"
            }
            guard indices.count == 1, let index = indices.first else { return nil }
            let ecu = ecus[index]
            let selected = plan.fields.compactMap { $0.read(from: ecu, at: target.endpoint) }
            guard selected.count == plan.fields.count else { return nil }

            let existing: [SSM4FactoryRead]
            switch plan.existing {
            case .comparison(let kind):
                guard let comparison = comparisons.first(where: { $0.kind == kind && $0.target.endpoint == target.endpoint })
                else { return nil }
                existing = comparison.reads
            case .telematics:
                existing = ecu.dtm.compactMap { factoryRead(for: ecu, parameter: $0) }
                guard existing.map(\.definition.request) == [[0x22, 0x10, 0x22], [0x22, 0x10, 0x33]] else { return nil }
            case nil:
                existing = []
            }
            let reads = existing + selected
            guard !reads.isEmpty, Set(reads.map(\.definition.request)).count == reads.count else { return nil }
            return .init(family: ecu.id, title: ecu.system, target: target, reads: reads, ecuIndex: index)
        }
    }
}

private struct ForesterSJReadSetPlan {
    enum Existing {
        case comparison(ForesterSJComparison.Kind)
        case telematics
    }

    let family: String
    let component: String
    let endpoint: DiagnosticEndpoint
    let fields: [Field]
    let existing: Existing?

    init(_ family: String, _ component: String, _ requestID: UInt32, _ responseID: UInt32,
         fields: [Field] = [], existing: Existing? = nil) {
        self.family = family
        self.component = component
        endpoint = .init(requestID: requestID, responseID: responseID)
        self.fields = fields
        self.existing = existing
    }

    // Each entry pins a route and the chosen channels from the regional Data Monitor table.
    // Larger sets only collect related signals needed for pairing with the CAN archive.
    static let all: [Self] = [
        .init("12002", "103", 0x7E0, 0x7E8, fields: [
            .init("939", 0xF40C, bytes: 2, divisor: 4, unit: "IDS_UNIT_RPM"),
            .init("940", 0xF40D, unit: "IDS_UNIT_KMH"),
            .init("932", 0xF405, offset: -40, unit: "IDS_UNIT_DEG_C"),
            .init("1133", 0xF45C, offset: -40, unit: "IDS_UNIT_DEG_C"),
            .init("282", 0x10A6, multiplier: 200, divisor: 51, decimals: 1, unit: "IDS_UNIT_PERCENT"),
            .init("324", 0x10DF, offset: -50, unit: "IDS_UNIT_DEG"),
            .init("363", 0x1121, bytes: 2, divisor: 4, unit: "IDS_UNIT_RPM"),
            .init("1673", 0x13BD, bytes: 2, signed: true, unit: "IDS_UNIT_SDIC13815")
        ], existing: .comparison(.charging)),
        .init("12022", "201", 0x7E1, 0x7E9, fields: [
            .init("385", 0x113E, bytes: 2, multiplier: 25, divisor: 64, decimals: 2),
            .init("384", 0x113D, bytes: 2, multiplier: 25, divisor: 64, decimals: 2),
            .init("1205", 0x10C6, codes: [1, 2, 3, 4, 5, 6]),
            .init("804", 0x1490, codes: [0, 1, 2, 3, 4, 5, 6, 7])
        ], existing: .comparison(.cvt)),
        .init("12052", "701", 0x7B0, 0x7B8, fields: [
            .flag("33", 0x104C), .flag("98", 0x106B),
            .wheel("6", 0x1024), .wheel("7", 0x1025), .wheel("8", 0x1026), .wheel("9", 0x1027),
            .init("11", 0x1029, bytes: 2, signed: true, multiplier: 10, decimals: 1, unit: "IDS_UNIT_DEG"),
            .init("14", 0x102C, signed: true, multiplier: 10, divisor: 10, decimals: 1, unit: "IDS_UNIT_SDIC12570"),
            .init("15", 0x102D, signed: true, multiplier: 10, divisor: 10, decimals: 1, unit: "IDS_UNIT_SDIC12570")
        ], existing: .comparison(.brakes)),
        .init("12418", "1201", 0x746, 0x74E, fields: [
            .init("35", 0x1041, bytes: 2, signed: true, decimals: 1, unit: "IDS_UNIT_DEG"),
            .init("33", 0x103E, signed: true, multiplier: 120, decimals: 3, unit: "IDS_UNIT_SDIC13815"),
            .init("34", 0x103F, signed: true, multiplier: 120, decimals: 3, unit: "IDS_UNIT_SDIC13815")
        ]),
        .init("12201", "501", 0x752, 0x75A, fields: [
            .flag("46", 0x105B), .flag("54", 0x1064), .flag("291", 0x108D),
            .flag("31", 0x104A), .flag("32", 0x104B), .flag("33", 0x104C), .flag("34", 0x104D), .flag("35", 0x104E),
            .flag("147", 0x1109), .flag("148", 0x110A),
            .flag("88", 0x10A5), .flag("89", 0x10A6), .flag("90", 0x10A7), .flag("91", 0x10A8)
        ]),
        .init("12401", "1101", 0x7C4, 0x7CC, fields: [
            .init("21", 0x123C), .flag("23", 0x1241), .flag("28", 0x1246)
        ]),
        .init("12440", "1601", 0x783, 0x78B, fields: [
            .wheel("18", 0x1061),
            .init("22", 0x1082, bytes: 2, multiplier: 160, divisor: 51, decimals: 1, unit: "IDS_UNIT_L"),
            .init("24", 0x1084, multiplier: 10, divisor: 2, decimals: 1, offset: -400, unit: "IDS_UNIT_DEG_C"),
            .flag("27", 0x10A1)
        ]),
        .init("12450", "1701", 0x7D5, 0x7DD, fields: [
            .flag("4", 0x1021), .flag("6", 0x1023),
            .init("85", 0x10A6, codes: [0, 0xF0, 0xFA, 0xFB, 0xFC, 0xFD, 0xFE, 0xFF])
        ]),
        .init("12071", "801", 0x753, 0x75B, existing: .comparison(.tirePressure)),
        .init("12425", "1401", 0x787, 0x78F, fields: [
            .init("146", 0x2081, codes: [0, 1]),
            .init("184", 0x2103, codes: [0, 1]), .init("185", 0x2104, codes: [0, 1])
        ]),
        .init("12530", "2001", 0x742, 0x74A, fields: [
            .flag("7", 0x1023), .flag("12", 0x1028), .flag("16", 0x102C), .flag("20", 0x1030)
        ]),
        .init("12531", "2002", 0x743, 0x74B, fields: [
            .flag("7", 0x1023), .flag("11", 0x1027), .flag("15", 0x102B), .flag("19", 0x102F)
        ]),
        .init("12081", "901", 0x756, 0x75E, fields: [
            .init("5", 0x1021, bytes: 2, bits: 3, codes: [0, 3, 5, 6])
        ]),
        .init("12091", "1001", 0x780, 0x788, fields: [
            .init("12", 0x101B, bytes: 2, decimals: 3, unit: "IDS_UNIT_V"),
            .init("7", 0x1046, codes: [1, 2, 3]), .init("8", 0x1047, codes: [1, 2, 3]),
            .flag("10", 0x1049)
        ]),
        .init("12536", "3201", 0x776, 0x77E, existing: .telematics)
    ]
}

private extension ForesterSJReadSetPlan {
    struct Field {
        let channel: String
        let did: UInt16
        let bytes: Int
        let bits: Int
        let signed: Bool
        let multiplier: Int
        let divisor: Int
        let decimals: Int
        let offset: Int
        let unit: String?
        let codes: Set<Int64>

        init(_ channel: String, _ did: UInt16, bytes: Int = 1, bits: Int? = nil, signed: Bool = false,
             multiplier: Int = 1, divisor: Int = 1, decimals: Int = 0, offset: Int = 0,
             unit: String? = nil, codes: Set<Int64> = []) {
            self.channel = channel
            self.did = did
            self.bytes = bytes
            self.bits = bits ?? bytes * 8
            self.signed = signed
            self.multiplier = multiplier
            self.divisor = divisor
            self.decimals = decimals
            self.offset = offset
            self.unit = unit
            self.codes = codes
        }

        static func flag(_ channel: String, _ did: UInt16) -> Self { .init(channel, did, codes: [0, 255]) }

        static func wheel(_ channel: String, _ did: UInt16) -> Self {
            .init(channel, did, bytes: 2, multiplier: 90, divisor: 160, decimals: 1, unit: "IDS_UNIT_KMH")
        }

        func read(from ecu: SSM4ReferenceCatalog.ECU, at endpoint: DiagnosticEndpoint) -> SSM4FactoryRead? {
            let rows = ecu.dtm.filter { $0.channelID == channel && $0.pid == String(format: "$%04X", did) }
            guard rows.count == 1, let row = rows.first,
                  let attributes = row.attributes, attributes["ReplaceId"] == nil,
                  row.conditions?.isEmpty == true, row.variableScaling?.isEmpty == true,
                  attributes["ByteLength"] == String(bytes), attributes["BytePos"] == "1",
                  attributes["BitPos"] == "7", attributes["BitSize"] == String(bits), attributes["Endian"] == "0",
                  attributes["Sign"] == (signed ? "1" : "0"), attributes["ConvMethod"] == (codes.isEmpty ? "2" : "1"),
                  attributes["LsbMul"] == String(multiplier), attributes["LsbDiv"] == String(divisor),
                  attributes["Significant"] == String(decimals), attributes["Offset"] == String(offset),
                  attributes["Unit"] == unit, let display = attributes["DispFlag"], ["3", "$03"].contains(display),
                  let support = attributes["SupportFlag"], ["2", "3", "6", "7", "$02", "$03", "$06", "$07"].contains(support),
                  let labels = enumeration(row.patterns) else { return nil }

            let decimal = pow(10.0, Double(decimals))
            let scale = DiagnosticScaling(multiplier: Double(multiplier), divisor: Double(divisor) * decimal,
                                          offset: Double(offset) / decimal)
            let readingUnit = codes.isEmpty ? (row.unit.isEmpty ? "scalar" : row.unit) : "status"
            let signal = DiagnosticSignalDefinition(id: channel, name: row.label, bitWidth: bits,
                                                    signed: signed, scaling: scale, unit: readingUnit,
                                                    enumeration: labels)
            let identifier = [UInt8(did >> 8), UInt8(truncatingIfNeeded: did)]
            let definition = DiagnosticCommandDefinition(
                id: "ssm4.na.forester17my.\(ecu.id).\(channel)", name: row.label, protocolName: "subaru-fhican-on-isotp",
                requestAddress: endpoint.requestID, responseAddress: endpoint.responseID,
                request: [0x22] + identifier, responsePrefix: [0x62] + identifier,
                signals: [signal], exactDataLength: bytes,
                provenance: [.init(sourceURL: "ssm4://SUBARU/NA/DB/\(ecu.id)_DTM.xml",
                                   license: "Local Subaru SSM4 installation", attribution: "Subaru")],
                applicability: .init(models: ["Forester"], modelYears: [2017], ecuIdentifiers: [ecu.id], markets: ["NA"]),
                verification: .init(notes: "Reviewed regional Data Monitor layout. Verify the live response on the identified module.")
            )
            guard (try? definition.validate()) != nil else { return nil }
            return .init(endpoint: endpoint, definition: definition)
        }

        private func enumeration(_ patterns: [SSM4ReferenceCatalog.Pattern]?) -> [Int64: String]? {
            guard let patterns, patterns.count == codes.count else { return nil }
            var labels: [Int64: String] = [:]
            for pattern in patterns {
                guard let value = pattern.attributes["Value"], value.first == "$",
                      let code = Int64(value.dropFirst(), radix: 16), codes.contains(code),
                      labels.updateValue(pattern.label, forKey: code) == nil else { return nil }
            }
            return labels
        }
    }
}
