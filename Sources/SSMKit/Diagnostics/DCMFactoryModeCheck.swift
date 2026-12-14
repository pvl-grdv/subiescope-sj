import Foundation

/// A Forester DCM inspection. Only the next documented read is exposed.
public struct DCMFactoryModeCheck: Sendable {
    public static let reportID = DCMFactoryModeAssessment.reportID
    public let target: SSM4IdentificationTarget
    private let index: Int
    private let identityPrefix: UInt8
    private let subscriptionLabels: [UInt8: String]
    private let codeLabels: [UInt32: String]

    private enum Step: String, Sendable {
        case identity = "DCM identity"
        case software = "DCM software"
        case subscription = "Subscription status"
        case dtcs = "DCM trouble codes"
        case menuSupport = "Set FactoryMode menu · 0206"
        case menuEquipment = "Set FactoryMode menu · 1020"
        case signal = "DCM signal strength"
        case voltage = "DCM battery voltage"

        var request: [UInt8] {
            switch self {
            case .identity: [0x22, 0xF1, 0x00]
            case .software: [0x22, 0xF1, 0x89]
            case .subscription: [0x22, 0x10, 0x32]
            case .dtcs: [0x19, 0x02, 0xFF]
            case .menuSupport: [0x22, 0x02, 0x06]
            case .menuEquipment: [0x22, 0x10, 0x20]
            case .signal: [0x22, 0x10, 0x22]
            case .voltage: [0x22, 0x10, 0x33]
            }
        }
    }

    private var pending: ArraySlice<Step>
    private let readsMenuConditions: Bool
    private let monitors: [Step: SSM4FactoryRead]
    public var includesSignalAndVoltage: Bool { !monitors.isEmpty }
    private var menuResults: [Step: Bool] = [:]
    private var rows: [DiagnosticSnapshot.Row] = []
    private var rejected: [String] = []
    private var subscription: UInt8?
    private var software: String?
    private var troubleCodes: UDSTroubleCodeReport?
    public var nextRequest: [UInt8]? { pending.first?.request }

    init(index: Int, target: SSM4IdentificationTarget, identityPrefix: UInt8,
         subscriptionLabels: [UInt8: String], codeLabels: [UInt32: String], readsMenuConditions: Bool = true,
         monitorReads: [SSM4FactoryRead] = []) {
        self.index = index
        self.target = target
        self.identityPrefix = identityPrefix
        self.subscriptionLabels = subscriptionLabels
        self.codeLabels = codeLabels
        self.readsMenuConditions = readsMenuConditions
        pending = [.identity, .software, .subscription, .dtcs]
        if readsMenuConditions { pending += [.menuSupport, .menuEquipment] }

        // Preserve the original plan when the local tables cannot qualify both channels.
        let extra: [Step] = [.signal, .voltage]
        if monitorReads.map(\.definition.request) == extra.map(\.request),
           monitorReads.allSatisfy({ $0.endpoint == target.endpoint }) {
            monitors = Dictionary(uniqueKeysWithValues: zip(extra, monitorReads))
            pending += extra
        } else {
            monitors = [:]
        }
    }

    private func report(at date: Date, note: String?) -> DiagnosticSnapshot.Report {
        let assessment = DCMFactoryModeAssessment.evaluate(subscription: subscription, software: software,
                                                          troubleCodes: troubleCodes)
        var resultRows = rows + assessment.rows
        if readsMenuConditions && pending.isEmpty {
            let state: String
            if menuResults.values.contains(false) { state = "Condition not met" }
            else if menuResults.count == 2 { state = "Both conditions met" }
            else { state = "Unknown" }
            resultRows.append(.init(label: "SSM4 Set FactoryMode menu", value: state,
                                    detail: "Menu conditions for the Forester NA 17MY in SSM4 28.6. Subaru bulletin 15-312-23R has its own service requirements."))
        }
        return .init(id: Self.reportID, section: .checks, title: "Telematics · Factory Mode",
                     capturedAt: date, rows: resultRows, note: note,
                     block: .init(endpoint: target.endpoint, name: "Telematics"))
    }

    public mutating func stopped(_ reason: String, at date: Date = Date()) -> DiagnosticSnapshot.Report {
        if let step = pending.first {
            rows.append(.init(label: step.rawValue, value: "Read stopped", detail: reason))
        }
        pending.removeAll()
        return report(at: date, note: reason)
    }

    public mutating func receive(_ reply: DiagnosticReply) -> DiagnosticSnapshot.Report {
        guard let step = pending.popFirst() else {
            return report(at: reply.receivedAt, note: "No read was pending.")
        }
        let raw = reply.payload.map { String(format: "%02X", $0) }.joined(separator: " ")
        let detail = "\(reply.receivedAt.ISO8601Format()) · \(raw)"
        var failure: String?
        do {
            switch step {
            case .identity:
                let data = try DiagnosticResponse.data(in: reply, endpoint: target.endpoint, requestService: 0x22,
                                                       positivePrefix: [0x62, 0xF1, 0x00])
                guard data.count == 3, data.first == identityPrefix,
                      target.select(ssmID: data)?.candidates == [index] else {
                    throw DiagnosticTransportError.unavailable("The reply did not identify the supported DCM variant.")
                }
                rows.append(.init(label: step.rawValue, value: "12536 · " + data.map { String(format: "%02X", $0) }.joined(),
                                  detail: detail))
            case .software:
                let data = try DiagnosticResponse.data(in: reply, endpoint: target.endpoint, requestService: 0x22,
                                                       positivePrefix: [0x62, 0xF1, 0x89])
                guard !data.isEmpty else { throw DiagnosticTransportError.malformed("Empty software identifier.") }
                software = SSM4SoftwareInformation(reply: reply).text
                rows.append(.init(label: step.rawValue, value: software ?? "Binary software identifier", detail: detail))
            case .subscription:
                let data = try DiagnosticResponse.data(in: reply, endpoint: target.endpoint, requestService: 0x22,
                                                       positivePrefix: [0x62, 0x10, 0x32])
                guard data.count == 1, let value = data.first else {
                    throw DiagnosticTransportError.malformed("Expected one subscription status byte.")
                }
                subscription = value
                rows.append(.init(label: step.rawValue, value: subscriptionLabels[value] ?? String(format: "Unknown (0x%02X)", value),
                                  detail: detail, measurement: .init(id: DCMFactoryModeAssessment.subscriptionMeasurementID,
                                                                     value: Double(value), unit: "status", measuredAt: reply.receivedAt)))
            case .dtcs:
                let codes = try DiagnosticServices.decodeDTCs(reply, endpoint: target.endpoint)
                troubleCodes = codes
                rows.append(.init(label: step.rawValue, value: String(format: "%d records · availability 0x%02X",
                                  codes.records.count, codes.statusAvailabilityMask), detail: detail))
                for record in codes.records {
                    let label: String
                    if let catalogLabel = codeLabels[record.code] {
                        label = catalogLabel
                    } else if record.code == 0x00C073 || record.code == 0x00C122 {
                        // These communication codes use the verified SAE low-word form on this DCM.
                        label = ELM327.troubleCode(UInt8(truncatingIfNeeded: record.code >> 8),
                                                  UInt8(truncatingIfNeeded: record.code))
                    } else {
                        label = String(format: "%06X", record.code)
                    }
                    rows.append(.init(label: label, value: String(format: "Status 0x%02X", record.status),
                                      detail: String(format: "Raw DTC %06X", record.code)))
                }
            case .menuSupport, .menuEquipment:
                // The two documented availability bits for the 12536 menu in SSM4 28.6.
                let data = try DiagnosticResponse.data(in: reply, endpoint: target.endpoint, requestService: 0x22,
                                                       positivePrefix: [0x62] + step.request.dropFirst())
                let firstCondition = step == .menuSupport
                guard data.count == (firstCondition ? 1 : 4) else {
                    throw DiagnosticTransportError.malformed("Unexpected length for the menu condition.")
                }
                let matched = firstCondition ? data[0] & 0x80 != 0 : data[2] & 0x40 != 0
                menuResults[step] = matched
                rows.append(.init(label: step.rawValue, value: matched ? "Condition met" : "Condition not met", detail: detail))
            case .signal, .voltage:
                guard let read = monitors[step] else {
                    throw DiagnosticTransportError.unavailable("DCM monitor definition unavailable.")
                }
                let signal = try read.decode(reply)
                let measurement = signal.value.map {
                    DiagnosticSnapshot.Measurement(id: read.id, value: $0, unit: signal.unit, measuredAt: reply.receivedAt)
                }
                let text = signal.value.map {
                    String(format: step == .voltage ? "%.2f" : "%.0f", $0) + " " + signal.unit
                } ?? "No reading"
                rows.append(.init(label: read.definition.name, value: text, detail: detail, measurement: measurement))
            }
        } catch {
            rows.append(.init(label: step.rawValue, value: error.localizedDescription, detail: detail))
            if case DiagnosticTransportError.negativeResponse(_, let nrc) = error, step != .identity,
               [0x11, 0x12, 0x31].contains(nrc) {
                rejected.append(step.rawValue)
            } else {
                failure = error.localizedDescription
                pending.removeAll()
            }
        }
        let note = rejected.isEmpty ? nil : "Unavailable reads: " + rejected.joined(separator: ", ")
        return report(at: reply.receivedAt, note: failure ?? (pending.isEmpty ? note : "Partial result"))
    }
}

extension SSM4ReferenceCatalog {
    public var dcmFactoryModeCheck: DCMFactoryModeCheck? {
        let endpoint = DiagnosticEndpoint(requestID: 0x776, responseID: 0x77E)
        guard let target = identificationTargets.first(where: { $0.endpoint == endpoint }),
              let index = target.candidateIndices.first(where: { ecus[$0].id == "12536" }) else { return nil }
        let ecu = ecus[index]
        guard ecu.catalogComponentID == "3201", ecu.sourceTables?["DataMonitorDb"] == "12536_DTM.xml",
              ecu.sourceTables?["DtcDb"] == "12536_DTC.xml",
              let rule = ecu.conditions.first(where: { $0.replacementID == "F_TLM_SSMID_15" })?.attributes,
              rule["Sid"] == "$22", rule["Pid"] == "$F100", rule["Condition"] == "1",
              rule["LogicalType"] == "0", rule["DataMask"] == "$FF", rule["DataPtn"] == "$15" else { return nil }
        let statusRows = ecu.dtm.filter { $0.channelID == "25" && $0.pid == "$1032" }
        guard statusRows.count == 1, let row = statusRows.first, let fields = row.attributes,
              row.conditions?.isEmpty == true, row.variableScaling?.isEmpty == true,
              fields["ByteLength"] == "1", fields["BytePos"] == "1", fields["BitPos"] == "7", fields["BitSize"] == "8",
              fields["ConvMethod"] == "1", fields["Endian"] == "0", fields["Sign"] == "0",
              let patterns = row.patterns else { return nil }
        var labels: [UInt8: String] = [:]
        for pattern in patterns {
            guard let hex = pattern.attributes["Value"], hex.hasPrefix("$"), let byte = UInt8(hex.dropFirst(), radix: 16),
                  labels.updateValue(pattern.label, forKey: byte) == nil else { return nil }
        }
        guard labels[0] != nil, labels[2] != nil else { return nil }
        var codes: [UInt32: String] = [:]
        for code in ecu.dtc {
            guard let hex = code.attributes?["DiagCode"], hex.hasPrefix("$"),
                  let value = UInt32(hex.dropFirst(), radix: 16) else { continue }
            codes[value] = "\(code.code) · \(code.label)"
        }
        return .init(index: index, target: target, identityPrefix: 0x15, subscriptionLabels: labels, codeLabels: codes,
                     readsMenuConditions: profile == "NA-Forester-17MY" && ecu.sourceTables?["EcuUtilityDb"] == "12536_UTL.xml",
                     monitorReads: ecu.dtm.compactMap { factoryRead(for: ecu, parameter: $0) })
    }
}
