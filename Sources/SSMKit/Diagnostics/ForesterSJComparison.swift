import Foundation

/// A bounded Mode 22 read plan from a reviewed regional SSM4 table.
public struct ForesterSJComparison: Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case charging, cvt, brakes, tirePressure

        public var title: String {
            switch self {
            case .charging: "Charging"
            case .cvt: "CVT Fluid Temperature"
            case .brakes: "Brake Control"
            case .tirePressure: "Tire Pressure"
            }
        }

        public var reportID: String { "forester-sj-\(rawValue)-comparison" }

        fileprivate var ecu: (id: String, component: String, endpoint: DiagnosticEndpoint) {
            switch self {
            case .charging: ("12002", "103", .engine)
            case .cvt: ("12022", "201", .init(requestID: 0x7E1, responseID: 0x7E9))
            case .brakes: ("12052", "701", .init(requestID: 0x7B0, responseID: 0x7B8))
            case .tirePressure: ("12071", "801", .init(requestID: 0x753, responseID: 0x75B))
            }
        }

        fileprivate var parameters: [(channel: String, pid: String)] {
            switch self {
            case .charging: [("724", "$1321"), ("725", "$1322"), ("294", "$10B2"), ("378", "$1137")]
            case .cvt: [("320", "$10D2")]
            case .brakes: [("41", "$1064"), ("13", "$102B"), ("20", "$1032"), ("21", "$1033")]
            case .tirePressure: []
            }
        }

        public var passiveSourceDescription: String {
            switch self {
            case .charging: "CAN 0x362 byte 6 is a raw voltage candidate. Its physical meaning is unconfirmed."
            case .cvt: "CAN 0x368 carries the broadcast CVT fluid temperature."
            case .brakes: "CAN 0x0D3 carries brake flags. The two brake pressure fields in 0x150 have raw values only."
            case .tirePressure: "Drive to wake the tire sensors, then read while parked. The results use the module’s four sensor slot numbers."
            }
        }

        public var passiveFrameIDs: [UInt32] {
            switch self {
            case .charging: [0x362]
            case .cvt: [0x368]
            case .brakes: [0x0D3, 0x150]
            case .tirePressure: []
            }
        }
    }

    public let kind: Kind
    public let target: SSM4IdentificationTarget
    public let reads: [SSM4FactoryRead]
    private let ecuIndex: Int
    public var ecuID: String { kind.ecu.id }

    fileprivate init(kind: Kind, target: SSM4IdentificationTarget, reads: [SSM4FactoryRead], ecuIndex: Int) {
        self.kind = kind
        self.target = target
        self.reads = reads
        self.ecuIndex = ecuIndex
    }

    /// A fresh identification exchange on this route must select this one family before the plan is sent.
    public func identifiedECU(from result: SSM4IdentificationResult) -> [UInt8]? {
        guard case .identified(let bytes, let selection?) = result, bytes.count == 3,
              selection.candidates == [ecuIndex], target.select(ssmID: bytes)?.candidates == [ecuIndex] else { return nil }
        return bytes
    }
}

extension SSM4ReferenceCatalog {
    public var foresterSJComparisons: [ForesterSJComparison] {
        guard profile == "NA-Forester-17MY" else { return [] }
        let targets = identificationTargets
        return ForesterSJComparison.Kind.allCases.compactMap { kind in
            let expected = kind.ecu
            guard let target = targets.first(where: { $0.endpoint == expected.endpoint }) else { return nil }
            let indices = target.candidateIndices.filter { index in
                let ecu = ecus[index]
                return ecu.id == expected.id && ecu.route?.componentID == expected.component &&
                    ecu.route?.parameterID == "101" && ecu.sourceTables?["DataMonitorDb"] == "\(expected.id)_DTM.xml"
            }
            guard indices.count == 1, let index = indices.first else { return nil }
            let ecu = ecus[index]
            if kind == .tirePressure {
                guard let reads = Self.tirePressureReads(ecu.dtm, endpoint: target.endpoint) else { return nil }
                return ForesterSJComparison(kind: kind, target: target, reads: reads, ecuIndex: index)
            }
            let reads = kind.parameters.compactMap { entry -> SSM4FactoryRead? in
                let rows = ecu.dtm.filter { $0.channelID == entry.channel && $0.pid == entry.pid }
                guard rows.count == 1, let row = rows.first else { return nil }
                switch (kind, row.pid) {
                case (.charging, "$1137"):
                    return Self.alternatorModeRead(row)
                case (.brakes, _):
                    return Self.brakeComparisonRead(row, endpoint: target.endpoint)
                default:
                    return factoryRead(for: ecu, parameter: row)
                }
            }
            guard reads.count == kind.parameters.count else { return nil }
            return ForesterSJComparison(kind: kind, target: target, reads: reads, ecuIndex: index)
        }
    }

    private static func alternatorModeRead(_ row: Parameter) -> SSM4FactoryRead? {
        guard let channel = SSM4ChargingCheck.channel(did: 0x1137, byteCount: 1, row: row),
              row.attributes?["Significant"] == "0",
              channel.definition.signals.first.map({ Set($0.enumeration.keys) }) == Set(Int64(0)...9) else { return nil }
        return .init(endpoint: .engine, definition: channel.definition)
    }

    private static func brakeComparisonRead(_ row: Parameter, endpoint: DiagnosticEndpoint) -> SSM4FactoryRead? {
        let format: (did: UInt16, byteCount: Int, multiplier: Int, divisor: Int)
        switch row.pid {
        case "$1064": format = (0x1064, 1, 1, 1)
        case "$102B": format = (0x102B, 2, 6530, 500)
        case "$1032": format = (0x1032, 2, 10, 2)
        case "$1033": format = (0x1033, 2, 10, 2)
        default: return nil
        }
        let isSwitch = format.did == 0x1064
        guard let fields = row.attributes, let patterns = row.patterns,
              row.conditions?.isEmpty == true, row.variableScaling?.isEmpty == true,
              fields["ByteLength"] == String(format.byteCount), fields["BytePos"] == "1", fields["BitPos"] == "7",
              fields["BitSize"] == String(format.byteCount * 8), fields["Endian"] == "0",
              fields["Sign"] == (isSwitch ? "0" : "1"), fields["ConvMethod"] == (isSwitch ? "1" : "2"),
              fields["LsbMul"] == String(format.multiplier), fields["LsbDiv"] == String(format.divisor),
              fields["Offset"] == "0", fields["Significant"] == (isSwitch ? "0" : "1") else { return nil }

        let scaling: DiagnosticScaling
        let unit: String
        var labels: [Int64: String] = [:]
        if isSwitch {
            guard row.unit.isEmpty, patterns.count == 2,
                  let off = patterns.first(where: { $0.attributes["Value"] == "$00" }),
                  let on = patterns.first(where: { $0.attributes["Value"] == "$FF" }) else { return nil }
            labels = [0: off.label, 255: on.label]
            unit = "status"
            scaling = .init()
        } else {
            guard row.unit == "bar", patterns.isEmpty else { return nil }
            unit = row.unit
            scaling = .init(multiplier: Double(format.multiplier), divisor: Double(format.divisor * 10))
        }
        let did = [UInt8(format.did >> 8), UInt8(truncatingIfNeeded: format.did)]
        let signal = DiagnosticSignalDefinition(id: row.channelID, name: row.label, bitWidth: format.byteCount * 8,
                                                signed: !isSwitch, scaling: scaling, unit: unit, enumeration: labels)
        let definition = DiagnosticCommandDefinition(
            id: "ssm4.na.forester17my.12052.\(row.channelID)", name: row.label, protocolName: "subaru-fhican-on-isotp",
            requestAddress: endpoint.requestID, responseAddress: endpoint.responseID,
            request: [0x22] + did, responsePrefix: [0x62] + did, signals: [signal], exactDataLength: format.byteCount,
            provenance: [.init(sourceURL: "ssm4://SUBARU/NA/DB/12052_DTM.xml",
                               license: "Local Subaru SSM4 installation", attribution: "Subaru")],
            applicability: .init(models: ["Forester"], modelYears: [2017], ecuIdentifiers: ["12052"], markets: ["NA"]),
            verification: .init(notes: "Reviewed OEM table on the identified Brake Control route. Live measurement comparison pending.")
        )
        guard (try? definition.validate()) != nil else { return nil }
        return .init(endpoint: endpoint, definition: definition)
    }
}
