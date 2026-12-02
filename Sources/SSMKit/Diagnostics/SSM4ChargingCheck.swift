import Foundation

/// A bounded read of documented charging channels from the selected SSM4
/// engine table. The catalog establishes the layout; each ECU reply is checked.
public struct SSM4ChargingCheck: Identifiable, Sendable {
    /// Stable identities for the three separate voltage measurement points.
    public enum VoltageSource: String, CaseIterable, Sendable {
        case batteryTerminals = "charging.battery-terminals"
        case engineECU = "charging.engine-ecu"
        case openPort = "charging.openport"

        public func measurement(_ value: Double?) -> DiagnosticSnapshot.Measurement? {
            guard let value, value.isFinite else { return nil }
            return .init(id: rawValue, value: value, unit: "V")
        }

        public func value(in measurements: [DiagnosticSnapshot.Measurement]) -> Double? {
            measurements.last { $0.id == rawValue && $0.unit == "V" && $0.value.isFinite }?.value
        }
    }

    public struct Channel: Identifiable, Sendable {
        public let id: UInt16
        public let definition: DiagnosticCommandDefinition

        public enum Outcome: Sendable {
            case value(DiagnosticDecodedSignal)
            case rejected(UInt8)
            case invalidReply(String)
        }

        public func voltageMeasurement(from outcome: Outcome) -> DiagnosticSnapshot.Measurement? {
            guard case .value(let signal) = outcome, signal.unit == "V" else { return nil }
            switch id {
            case 0x42: return VoltageSource.engineECU.measurement(signal.value)
            case 0x1321: return VoltageSource.batteryTerminals.measurement(signal.value)
            default: return nil
            }
        }

        public func interpret(_ reply: DiagnosticReply) -> Outcome {
            do {
                _ = try DiagnosticResponse.data(in: reply, endpoint: .engine,
                    requestService: definition.request[0], positivePrefix: definition.responsePrefix)
                let readings = try DiagnosticDefinitionDecoder.decode(response: reply.payload, from: reply.responseID,
                                                                      using: definition)
                guard let reading = readings.first else { return .invalidReply("The ECU returned no value.") }
                return .value(reading)
            } catch DiagnosticTransportError.negativeResponse(_, let code) {
                return .rejected(code)
            } catch {
                return .invalidReply(String(describing: error))
            }
        }
    }

    public let target: SSM4IdentificationTarget
    public let channels: [Channel]
    let tableIndex: Int
    public var id: DiagnosticEndpoint { target.id }

    public func engineIdentity(from result: SSM4IdentificationResult) -> [UInt8]? {
        guard case .identified(let bytes, let match?) = result,
              match.candidates == [tableIndex] else { return nil }
        return bytes
    }

    public static let engineVoltage = Channel(id: 0x42, definition: .init(
        id: "obd.engine.supply-voltage", name: "ECM supply voltage (OBD)", protocolName: "obd-iso15765",
        requestAddress: DiagnosticEndpoint.engine.requestID, responseAddress: DiagnosticEndpoint.engine.responseID,
        request: [0x01, 0x42], responsePrefix: [0x41, 0x42],
        signals: [.init(id: "voltage", name: "ECM supply voltage", bitWidth: 16,
                        scaling: .init(divisor: 1_000), unit: "V")], exactDataLength: 2,
        provenance: [.init(sourceURL: "https://ww2.arb.ca.gov/sites/default/files/barcu/regact/2021/obd2021/fro-obdii.pdf",
                           license: "SAE J1979 reference", attribution: "SAE International")]
    ))

    /// A small allowlist for the fields researched for ECU 12002. Lengths and
    /// layout must also agree with the local table before a channel is offered.
    fileprivate static let fields: [(did: UInt16, channelID: String, bytes: Int)] = [
        (0x1135, "376", 1), (0x1136, "377", 1), (0x1137, "378", 1), (0x10B2, "294", 1),
        (0x1321, "724", 2), (0x1322, "725", 4), (0x1323, "726", 2), (0x1324, "727", 2)
    ]

    static func gaugeRead(for row: SSM4ReferenceCatalog.Parameter) -> SSM4FactoryRead? {
        guard row.pid.hasPrefix("$"), let did = UInt16(row.pid.dropFirst(), radix: 16),
              let field = fields.first(where: { $0.did == did && $0.channelID == row.channelID }) else { return nil }

        let unit: String
        let scaling: DiagnosticScaling
        switch did {
        case 0x10B2: (unit, scaling) = ("%", .init())
        case 0x1321: (unit, scaling) = ("V", .init(multiplier: 10, divisor: 10_000))
        case 0x1322: (unit, scaling) = ("A", .init(multiplier: 10, divisor: 10_000, offset: -2_000))
        default: return nil
        }
        guard let channel = channel(did: did, byteCount: field.bytes, row: row),
              let signal = channel.definition.signals.first,
              signal.unit == unit, signal.scaling == scaling else { return nil }
        return .init(endpoint: .engine, definition: channel.definition)
    }

    fileprivate static func channel(did: UInt16, byteCount: Int,
                                    row: SSM4ReferenceCatalog.Parameter) -> Channel? {
        guard let attributes = row.attributes, row.conditions?.isEmpty == true, row.variableScaling?.isEmpty == true,
              attributes["ByteLength"] == String(byteCount), attributes["BytePos"] == "1",
              attributes["BitPos"] == "7", attributes["BitSize"] == String(byteCount * 8),
              attributes["Endian"] == "0", attributes["Sign"] == "0",
              let digits = Int(attributes["Significant"] ?? ""), (0...1).contains(digits) else { return nil }

        let unit: String
        let scaling: DiagnosticScaling
        var enumeration: [Int64: String] = [:]
        if did == 0x1137 {
            guard attributes["ConvMethod"] == "1", let patterns = row.patterns, !patterns.isEmpty else { return nil }
            for pattern in patterns {
                guard let hex = pattern.attributes["Value"], hex.hasPrefix("$"),
                      let value = Int64(hex.dropFirst(), radix: 16), enumeration[value] == nil else { return nil }
                enumeration[value] = pattern.label
            }
            unit = "mode"
            scaling = .init()
        } else {
            guard attributes["ConvMethod"] == "2", row.patterns?.isEmpty == true,
                  let multiplier = Double(attributes["LsbMul"] ?? ""),
                  let divisor = Double(attributes["LsbDiv"] ?? ""),
                  let offset = Double(attributes["Offset"] ?? "") else { return nil }
            let decimal = digits == 0 ? 1.0 : 10.0
            unit = row.unit
            scaling = .init(multiplier: multiplier, divisor: divisor * decimal, offset: offset / decimal)
        }

        let percent = did == 0x1324 || did == 0x10B2
        let signal = DiagnosticSignalDefinition(id: row.channelID, name: row.label, bitWidth: byteCount * 8,
            scaling: scaling, unit: unit, minimum: percent ? 0 : nil, maximum: percent ? 100 : nil,
            enumeration: enumeration)
        let bytes = [UInt8(did >> 8), UInt8(truncatingIfNeeded: did)]
        let definition = DiagnosticCommandDefinition(
            id: "ssm4.na.forester17my.12002.\(row.channelID)", name: row.label, protocolName: "subaru-fhican-on-isotp",
            requestAddress: DiagnosticEndpoint.engine.requestID, responseAddress: DiagnosticEndpoint.engine.responseID,
            request: [0x22] + bytes, responsePrefix: [0x62] + bytes, signals: [signal], exactDataLength: byteCount,
            provenance: [.init(sourceURL: "ssm4://SUBARU/NA/DB/12002_DTM.xml",
                               license: "Local Subaru SSM4 installation", attribution: "Subaru")],
            applicability: .init(models: ["Forester"], modelYears: [2017], ecuIdentifiers: ["12002"], markets: ["NA"])
        )
        guard (try? definition.validate()) != nil else { return nil }
        return Channel(id: did, definition: definition)
    }
}

extension SSM4ReferenceCatalog {
    public var chargingCheck: SSM4ChargingCheck? {
        guard let target = identificationTargets.first(where: { $0.endpoint == .engine }),
              let index = target.candidateIndices.first(where: { ecus[$0].id == "12002" }),
              ecus[index].sourceTables?["DataMonitorDb"] == "12002_DTM.xml" else { return nil }
        let channels = SSM4ChargingCheck.fields.compactMap { field -> SSM4ChargingCheck.Channel? in
            let pid = String(format: "$%04X", field.did)
            let rows = ecus[index].dtm.filter { $0.channelID == field.channelID && $0.pid == pid }
            guard rows.count == 1, let row = rows.first else { return nil }
            return SSM4ChargingCheck.channel(did: field.did, byteCount: field.bytes, row: row)
        }
        guard !channels.isEmpty else { return nil }
        return .init(target: target, channels: channels, tableIndex: index)
    }
}
