import Foundation

/// A point-in-time read of the four numbered TPMS slots.
public struct SSM4TirePressureReading: Sendable {
    public let capturedAt: Date
    public let pressureKPa: [Double?]

    fileprivate static let slots = 1...4
    fileprivate static let pressureReadID = "ssm4.na.forester17my.12071.1022"

    public init?(snapshot: DiagnosticSnapshot) {
        guard let report = snapshot.reports.first(where: {
            $0.section == .checks && $0.id == ForesterSJComparison.Kind.tirePressure.reportID
        }) else { return nil }

        capturedAt = report.capturedAt
        pressureKPa = Self.slots.map { slot in
            let id = SSM4FactoryRead.groupedMeasurementID(readID: Self.pressureReadID,
                                                         signalID: Self.channel(for: slot, isPressure: true))
            return report.rows.lazy.compactMap(\.measurement).first {
                $0.id == id && $0.unit == "kPa" && $0.value.isFinite && $0.value > 0
            }?.value
        }
    }

    fileprivate static func channel(for slot: Int, isPressure: Bool) -> String {
        String(slot + (isPressure ? 5 : 1))
    }
}

extension SSM4ReferenceCatalog {
    static func tirePressureReads(_ rows: [Parameter], endpoint: DiagnosticEndpoint) -> [SSM4FactoryRead]? {
        guard let states = tirePressureRead(rows, endpoint: endpoint, isPressure: false),
              let pressures = tirePressureRead(rows, endpoint: endpoint, isPressure: true) else { return nil }
        return [states, pressures]
    }

    private static func tirePressureRead(_ rows: [Parameter], endpoint: DiagnosticEndpoint,
                                         isPressure: Bool) -> SSM4FactoryRead? {
        let pid = isPressure ? "$1022" : "$1021"
        let fields = rows.filter { $0.pid == pid }
        guard fields.count == 4 else { return nil }
        let signals = SSM4TirePressureReading.slots.compactMap { slot -> DiagnosticSignalDefinition? in
            let channel = SSM4TirePressureReading.channel(for: slot, isPressure: isPressure)
            guard let row = fields.first(where: { $0.channelID == channel }) else { return nil }
            return tirePressureSignal(row, slot: slot, isPressure: isPressure)
        }
        guard signals.count == 4 else { return nil }
        let did: [UInt8] = [0x10, isPressure ? 0x22 : 0x21]
        let definition = DiagnosticCommandDefinition(
            id: isPressure ? SSM4TirePressureReading.pressureReadID : "ssm4.na.forester17my.12071.1021",
            name: isPressure ? "Sensor pressures" : "Sensor states", protocolName: "subaru-fhican-on-isotp",
            requestAddress: endpoint.requestID, responseAddress: endpoint.responseID,
            request: [0x22] + did, responsePrefix: [0x62] + did, signals: signals, exactDataLength: 4,
            provenance: [.init(sourceURL: "ssm4://SUBARU/NA/DB/12071_DTM.xml",
                               license: "Local Subaru SSM4 installation", attribution: "Subaru")],
            applicability: .init(models: ["Forester"], modelYears: [2017], ecuIdentifiers: ["12071"], markets: ["NA"]),
            verification: .init(notes: "Paired pressure and state responses observed on the identified TPMS route after a drive.")
        )
        guard (try? definition.validate()) != nil else { return nil }
        return .init(endpoint: endpoint, definition: definition)
    }

    private static func tirePressureSignal(_ row: Parameter, slot: Int, isPressure: Bool) -> DiagnosticSignalDefinition? {
        guard let fields = row.attributes, let patterns = row.patterns,
              row.conditions?.isEmpty == true, row.variableScaling?.isEmpty == true,
              fields["ByteLength"] == "4", fields["BytePos"] == String(slot), fields["BitPos"] == "7",
              fields["BitSize"] == "8", fields["Endian"] == "0", fields["Sign"] == "0",
              fields["ConvMethod"] == (isPressure ? "2" : "1"), fields["Significant"] == (isPressure ? "1" : "0"),
              fields["LsbMul"] == (isPressure ? "13790" : "1"), fields["LsbDiv"] == (isPressure ? "1000" : "1"),
              fields["Offset"] == "0" else { return nil }

        let scaling: DiagnosticScaling
        let unit: String
        let labels: [Int64: String]
        if isPressure {
            guard row.unit.lowercased() == "kpa" || fields["Unit"] == "IDS_UNIT_KPA", patterns.isEmpty else { return nil }
            scaling = .init(multiplier: 13790, divisor: 10000)
            unit = "kPa"
            labels = [:]
        } else {
            guard row.unit.isEmpty, let states = tirePressureStates(patterns) else { return nil }
            scaling = .init()
            unit = "status"
            labels = states
        }

        return .init(id: row.channelID, name: "Sensor \(slot) \(isPressure ? "pressure" : "status")",
                     byteOffset: slot - 1, bitWidth: 8, scaling: scaling, unit: unit,
                     nullBounds: .init(atOrBelow: 0), enumeration: labels)
    }

    private static func tirePressureStates(_ patterns: [Pattern]) -> [Int64: String]? {
        let codes: Set<Int64> = [0x00, 0x01, 0x03, 0x05, 0x07, 0x0B, 0x0F]
        guard patterns.count == codes.count else { return nil }
        var labels: [Int64: String] = [:]
        for pattern in patterns {
            guard let value = pattern.attributes["Value"], value.first == "$",
                  let code = Int64(value.dropFirst(), radix: 16), codes.contains(code),
                  !pattern.label.isEmpty, labels.updateValue(pattern.label, forKey: code) == nil else { return nil }
        }
        return labels
    }
}
