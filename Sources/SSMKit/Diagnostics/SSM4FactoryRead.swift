import Foundation

public struct SSM4SupplyMonitor: Sendable {
    private var recent: [Double] = []
    private let activity: String

    public init(activity: String = "SSM4") {
        self.activity = activity
    }

    public mutating func check(_ volts: Double) throws {
        func reading(_ volts: Double) -> String {
            String(format: "%.3f V", locale: Locale(identifier: "en_US_POSIX"), volts)
        }
        guard volts.isFinite else {
            throw DiagnosticTransportError.unavailable("\(activity) stopped. The adapter supplied an invalid voltage reading.")
        }
        guard (10.5...16).contains(volts) else {
            throw DiagnosticTransportError.unavailable("\(activity) stopped. Adapter supply \(reading(volts)) is outside the 10.5–16.0 V read range.")
        }

        recent.append(volts)
        if recent.count > 3 { recent.removeFirst() }
        // A read-only session may have no RPM data. Evaluate supply directly, including both range boundaries.
        if recent.count == 3, !recent.allSatisfy(Checks.normalChargingVoltage.contains),
           recent[0] > recent[1], recent[1] > volts, recent[0] - volts >= 0.15 {
            let trend = recent.map(reading).joined(separator: " → ")
            throw DiagnosticTransportError.unavailable("\(activity) stopped. Adapter supply is falling (\(trend)).")
        }
    }
}

/// An explicit read from a factory route and a reviewed parameter layout.
public struct SSM4FactoryRead: Identifiable, Sendable {
    public let endpoint: DiagnosticEndpoint
    public let definition: DiagnosticCommandDefinition

    public var id: String { definition.id }

    public var loggerParameter: ParameterDefinition {
        let unit = definition.signals[0].unit
        var conversion = Conversion(units: unit, expression: "x", format: unit == "V" ? "0.0000" : "0")
        if endpoint == .engine {
            switch unit {
            case "A":
                conversion.format = "0.00"
                conversion.gaugeMin = -150
                conversion.gaugeMax = 150
            case "V":
                conversion.gaugeMin = 0
                conversion.gaugeMax = 20
            case "%":
                conversion.gaugeMin = 0
                conversion.gaugeMax = 100
            default: break
            }
        }
        return .init(id: id, name: definition.name, description: "Subaru SSM4 factory parameter",
                     kind: .extended, conversions: [conversion])
    }

    func sample(using client: DiagnosticOBDClient) throws -> (value: Double?, time: Date) {
        let reply = try client.request(definition.request, endpoint: endpoint, timeout: 1)
        return (try decode(reply).value, reply.receivedAt)
    }

    /// The pilot groups only the three reviewed live charging gauges for ECM 12002.
    /// Their combined request fits a single classic ISO-TP frame.
    var groupedDID: [UInt8]? {
        guard endpoint == .engine, definition.protocolName == "subaru-fhican-on-isotp",
              definition.applicability.ecuIdentifiers == ["12002"],
              definition.request.count == 3, definition.request.first == 0x22 else { return nil }
        let did = Array(definition.request.dropFirst())
        guard definition.responsePrefix == [0x62] + did else { return nil }
        switch (id, did, definition.exactDataLength) {
        case ("ssm4.na.forester17my.12002.294", [0x10, 0xB2], 1),
             ("ssm4.na.forester17my.12002.724", [0x13, 0x21], 2),
             ("ssm4.na.forester17my.12002.725", [0x13, 0x22], 4):
            return did
        default:
            return nil
        }
    }

    /// Nil means that the ECU declined this group or returned a valid subset.
    /// The session can then schedule each reading individually.
    static func sampleGroup(_ reads: [Self], using client: DiagnosticOBDClient)
        throws -> (values: [String: Double], time: Date)? {
        let identifiers = reads.compactMap(\.groupedDID)
        guard (2...3).contains(reads.count), identifiers.count == reads.count,
              Set(identifiers).count == reads.count else {
            throw DiagnosticTransportError.invalidRequest("A factory group requires two or three distinct qualified engine readings.")
        }

        let endpoint = DiagnosticEndpoint.engine
        let reply: DiagnosticReply
        let data: [UInt8]
        do {
            reply = try client.request([0x22] + identifiers.flatMap { $0 }, endpoint: endpoint, timeout: 1)
            data = try DiagnosticResponse.data(in: reply, endpoint: endpoint, requestService: 0x22,
                                               positivePrefix: [0x62])
        } catch DiagnosticTransportError.negativeResponse(service: 0x22, code: let code)
                    where [0x13, 0x14, 0x31].contains(code) {
            return nil
        }

        guard !data.isEmpty else {
            throw DiagnosticTransportError.malformed("The grouped factory response contained no records.")
        }
        var pending = Dictionary(uniqueKeysWithValues: zip(identifiers, reads))
        var values: [String: Double] = [:]
        var index = 0
        while index < data.count {
            guard data.count - index >= 2 else {
                throw DiagnosticTransportError.malformed("Truncated identifier in a grouped factory response.")
            }
            let did = Array(data[index..<(index + 2)])
            guard let read = pending.removeValue(forKey: did) else {
                throw DiagnosticTransportError.malformed("Unknown or repeated identifier in a grouped factory response.")
            }
            guard let size = read.definition.exactDataLength, size <= data.count - index - 2 else {
                throw DiagnosticTransportError.malformed("Truncated value in a grouped factory response.")
            }
            let end = index + 2 + size
            let record = DiagnosticReply(responseID: reply.responseID, payload: [0x62] + data[index..<end],
                                         receivedAt: reply.receivedAt,
                                         adapterTimestampMicroseconds: reply.adapterTimestampMicroseconds)
            values[read.id] = try read.decode(record).value
            index = end
        }
        guard pending.isEmpty else { return nil }
        return (values, reply.receivedAt)
    }

    public func measurementID(for signal: DiagnosticDecodedSignal) -> String {
        guard definition.signals.count > 1 else { return id }
        return Self.groupedMeasurementID(readID: id, signalID: signal.signalID)
    }

    static func groupedMeasurementID(readID: String, signalID: String) -> String {
        "\(readID)/\(signalID)"
    }

    public func decode(_ reply: DiagnosticReply) throws -> DiagnosticDecodedSignal {
        guard let signal = try decodeSignals(reply).first else {
            throw DiagnosticTransportError.malformed("The factory reading did not contain a value.")
        }
        return signal
    }

    public func decodeSignals(_ reply: DiagnosticReply) throws -> [DiagnosticDecodedSignal] {
        _ = try DiagnosticResponse.data(in: reply, endpoint: endpoint, requestService: 0x22,
                                        positivePrefix: definition.responsePrefix)
        return try DiagnosticDefinitionDecoder.decode(response: reply.payload, from: reply.responseID,
                                                      using: definition)
    }
}

extension SSM4ReferenceCatalog {
    public func factoryRead(for ecu: ECU, parameter: Parameter) -> SSM4FactoryRead? {
        // Offer only reviewed layouts and routes with captured ECU replies.
        guard profile == "NA-Forester-17MY",
              ecu.sourceTables?["DataMonitorDb"] == "\(ecu.id)_DTM.xml",
              let route = ecu.route, route.parameterID == "101",
              route.handler == "CMD_FhiCan.dll", route.protocolID == 6,
              route.bitRate == 500_000, route.connectFlags == 0, route.transmitFlags == 0x40,
              route.additionalAddress == nil, let tx = route.requestID, let rx = route.responseID,
              parameter.conditions?.isEmpty == true,
              parameter.variableScaling?.isEmpty == true else { return nil }

        let endpoint = DiagnosticEndpoint(requestID: tx, responseID: rx)
        if ecu.id == "12002", route.componentID == "103", endpoint == .engine {
            return SSM4ChargingCheck.gaugeRead(for: parameter)
        }

        guard let fields = parameter.attributes,
              fields["ByteLength"] == "1", fields["BytePos"] == "1", fields["BitPos"] == "7",
              fields["BitSize"] == "8", fields["Endian"] == "0", fields["Sign"] == "0" else { return nil }

        let expectedFingerprint: String
        let unit: String
        let scaling: DiagnosticScaling
        let nullBounds: DiagnosticNullBounds
        let maximum: Double?
        switch (ecu.id, route.componentID, tx, rx, parameter.channelID, parameter.pid) {
        case ("12022", "201", 0x7E1, 0x7E9, "320", "$10D2"):
            expectedFingerprint = "f296a2d222c595f8e2c920b7915d85592f7a2abc3ee3919b4afef53b5083d658"
            (unit, scaling, nullBounds, maximum) = ("°C", .init(offset: -50), .init(), nil)
        case ("12536", "3201", 0x776, 0x77E, "5", "$1022"):
            expectedFingerprint = "1b3bc0ed9c3e5a54ae0a704a21002f0ed7bd69965d1d910757c5688bb35c6f2a"
            (unit, scaling, nullBounds, maximum) = ("%", .init(), .init(), 100)
        case ("12536", "3201", 0x776, 0x77E, "26", "$1033"):
            expectedFingerprint = "c41c1670a35e7574beba786ba4c387a768bb5cdc1db1f2eb4c5b5fb4fb03cf88"
            (unit, scaling, nullBounds, maximum) = ("V", .init(multiplier: 727, divisor: 10_000, offset: 0.0363),
                .init(atOrAbove: 255 * 727.0 / 10_000 + 0.0363), nil)
        default: return nil
        }
        // Pin the reviewed scaling and sentinel metadata without embedding factory table rows.
        let keys = ["ConvMethod", "Significant", "Unit", "LsbMul", "LsbDiv", "Offset"]
        var metadata = keys.compactMap { fields[$0] }
        guard metadata.count == keys.count, let patterns = parameter.patterns, patterns.count <= 1 else { return nil }
        if let pattern = patterns.first {
            guard let value = pattern.attributes["Value"], let label = pattern.attributes["Str"] else { return nil }
            metadata += [value, label]
        }
        let fingerprint = metadata.map { "\($0.utf8.count):\($0)" }.joined()
        guard Platform.sha256Hex(Data(fingerprint.utf8)) == expectedFingerprint else { return nil }
        guard let did = UInt16(parameter.pid.dropFirst(), radix: 16) else { return nil }
        let bytes = [UInt8(did >> 8), UInt8(truncatingIfNeeded: did)]
        let definition = DiagnosticCommandDefinition(
            id: "ssm4.na.forester17my.\(ecu.id).\(parameter.channelID)", name: parameter.label,
            protocolName: "subaru-fhican-on-isotp",
            requestAddress: endpoint.requestID, responseAddress: endpoint.responseID,
            request: [0x22] + bytes, responsePrefix: [0x62] + bytes,
            signals: [.init(id: parameter.channelID, name: parameter.label, bitWidth: 8, scaling: scaling,
                            unit: unit, maximum: maximum, nullBounds: nullBounds)],
            exactDataLength: 1,
            provenance: [.init(sourceURL: "ssm4://SUBARU/NA/DB/\(ecu.id)_DTM.xml",
                               license: "Local Subaru SSM4 installation", attribution: "Subaru")],
            applicability: .init(models: ["Forester"], modelYears: [2017], ecuIdentifiers: [ecu.id], markets: ["NA"]),
            verification: .init(notes: "Factory route and channel. Identify the connected ECU before logging.")
        )
        guard (try? definition.validate()) != nil else { return nil }
        return SSM4FactoryRead(endpoint: endpoint, definition: definition)
    }
}
