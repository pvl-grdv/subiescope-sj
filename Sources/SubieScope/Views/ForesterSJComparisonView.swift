import SSMKit
import SwiftUI

struct ForesterSJComparisonView: View {
    @Environment(AppModel.self) private var model
    @Environment(DiagnosticWorkspace.self) private var workspace
    @Environment(SSM4ReferenceSource.self) private var source
    @Environment(\.openSettings) private var openSettings
    @State private var selectedKind: ForesterSJComparison.Kind?
    @State private var task: Task<Void, Never>?
    @State private var message: String?
    nonisolated private static let broadcastDecoder = try? CANDecoder(profile: .foresterSJ())
    private let fixedKind: ForesterSJComparison.Kind?

    init(fixedKind: ForesterSJComparison.Kind? = nil) {
        self.fixedKind = fixedKind
    }

    private var comparisonKinds: [ForesterSJComparison.Kind] {
        ForesterSJComparison.Kind.allCases.filter { $0 != .tirePressure }
    }

    private var kind: ForesterSJComparison.Kind {
        if let fixedKind { return fixedKind }
        if let selectedKind { return selectedKind }
        return comparisonKinds.compactMap { kind in report(for: kind).map { (kind, $0.capturedAt) } }
            .max(by: { $0.1 < $1.1 })?.0 ?? .charging
    }

    private var comparison: ForesterSJComparison? {
        source.selection?.catalog.foresterSJComparisons.first { $0.kind == kind }
    }

    private var unavailableReason: String? {
        if workspace.isShowingSaved { return "Return to the current session before reading." }
        if source.isLoading { return "Wait for the diagnostic catalog to load." }
        guard source.selection?.installation != nil, comparison != nil else {
            return "Choose the regional Forester MY2017 SSM4 XML tables in Settings."
        }
        guard model.connection.isConnected, model.activePassiveProfile == .foresterSJ,
              let client = model.obdSession?.client as? DiagnosticOBDClient,
              client.transport is J2534DiagnosticTransport, client.endpoint == .engine else {
            return "Connect with OpenPort 2.0 using the Forester SJ profile."
        }
        if !source.matchesVIN(model.obdInfo?.vin) { return "The selected profile does not match the connected vehicle." }
        if model.isRecording && !model.isRecordingMixedCAN { return "Stop the current recording before reading." }
        guard let frame = model.comparisonCANFrame(ForesterCANDashboard.wheelsID), let decoder = Self.broadcastDecoder,
              case .decoded(_, let wheels) = decoder.decode(frame), wheels.count == 4,
              wheels.allSatisfy({ !$0.isOutsideDeclaredRange && $0.value == 0 }) else {
            return "Wait for a current CAN frame showing all four wheels stationary."
        }
        return nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(fixedKind?.title ?? "CAN Comparisons").font(.title2.bold())
                if fixedKind == nil {
                    Picker("Read Set", selection: Binding(get: { kind }, set: { selectedKind = $0; message = nil })) {
                        ForEach(comparisonKinds, id: \.self) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(task != nil)
                    .frame(maxWidth: 495)
                }

                Text(kind.passiveSourceDescription).foregroundStyle(.secondary)
                if let comparison, fixedKind == nil {
                    Text(comparison.reads.map(\.definition.name).joined(separator: " · "))
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let report = report(for: kind) { DiagnosticReportsView(reports: [report]) }
                if let unavailableReason { Text(unavailableReason).foregroundStyle(.secondary) }
                if source.selection?.installation == nil {
                    Button("Open Diagnostic Data Settings…") {
                        workspace.settingsTab = .definitions
                        openSettings()
                    }
                }
                if !workspace.isShowingSaved {
                    HStack {
                        if let task {
                            ProgressView().controlSize(.small)
                            Button("Stop") { task.cancel() }
                        } else {
                            Button("Read Once", action: read).buttonStyle(.borderedProminent)
                                .disabled(unavailableReason != nil)
                            Text("Park with the ignition on before reading.").foregroundStyle(.secondary)
                        }
                        if let message { Text(message).foregroundStyle(.secondary).textSelection(.enabled) }
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onDisappear { task?.cancel() }
        .onChange(of: model.connectionGeneration) { task?.cancel() }
        .onChange(of: source.selection?.id) { task?.cancel() }
        .onChange(of: source.isLoading) { if source.isLoading { task?.cancel() } }
        .onChange(of: workspace.isShowingSaved) { if workspace.isShowingSaved { task?.cancel() } }
    }

    private func report(for kind: ForesterSJComparison.Kind) -> DiagnosticSnapshot.Report? {
        workspace.displayed?.reports.first { $0.section == .checks && $0.id == kind.reportID }
    }

    private func read() {
        guard task == nil, unavailableReason == nil, let comparison,
              let session = model.obdSession, let client = session.client as? DiagnosticOBDClient else { return }
        let generation = model.connectionGeneration
        let sourceID = source.selection?.id
        let context = workspace.context(model: model, source: source)
        let knownVIN = model.obdInfo?.vin
        message = "Verifying the vehicle and ECU…"
        task = Task {
            defer { task = nil }
            var supply = SSM4SupplyMonitor()
            var rows: [DiagnosticSnapshot.Row] = []
            var completedReads = 0
            var lastReply = Date.now

            @MainActor func validateConnection() throws {
                try Task.checkCancellation()
                guard model.obdSession === session, model.connectionGeneration == generation,
                      source.selection?.id == sourceID, unavailableReason == nil else { throw CancellationError() }
            }

            @MainActor func save(note: String?) {
                guard !rows.isEmpty, model.connectionGeneration == generation, source.selection?.id == sourceID,
                      !workspace.isShowingSaved else { return }
                let finishedRows = rows + comparison.kind.passiveFrameIDs.map { id in
                    model.comparisonCANFrame(id).flatMap(Self.passiveRow) ??
                        .init(label: String(format: "CAN 0x%03X", id), value: "No fresh usable frame")
                }
                workspace.record(.init(id: comparison.kind.reportID, section: .checks, title: comparison.kind.title,
                                       capturedAt: lastReply, rows: finishedRows, note: note,
                                       block: .init(endpoint: comparison.target.endpoint, name: comparison.kind.title)),
                                 context: context)
            }

            do {
                let vin: String? = try await session.run { _ in
                    try supply.check(client.identificationVoltage())
                    if let knownVIN { return knownVIN }
                    return try client.readVIN()
                }
                try validateConnection()
                guard let vin, source.matchesVIN(vin) else {
                    message = "The Forester MY2017 profile could not be verified."
                    return
                }
                let identity = try await session.run { _ in try client.identifySSM4(comparison.target) }
                try validateConnection()
                guard let bytes = comparison.identifiedECU(from: identity) else {
                    message = "The ECU did not identify as family \(comparison.ecuID)."
                    return
                }
                rows.append(.init(label: "ECU \(comparison.ecuID)", value: Self.hex(bytes)))
                for read in comparison.reads {
                    try validateConnection()
                    message = "Reading \(read.definition.name)…"
                    let reply = try await session.run { _ in
                        try supply.check(client.identificationVoltage())
                        return try client.request(read.definition.request, endpoint: comparison.target.endpoint,
                                                  timeout: client.requestTimeout)
                    }
                    try validateConnection()
                    lastReply = reply.receivedAt
                    let detail = "\(Self.timestamp(reply.receivedAt)) · \(Self.hex(reply.payload))"
                    do {
                        let signals = try read.decodeSignals(reply)
                        rows += zip(read.definition.signals, signals).map { definition, signal in
                            let grouped = read.definition.signals.count > 1
                            let label = grouped ? definition.name : read.definition.name
                            let id = read.measurementID(for: signal)
                            return .init(label: label, value: Self.displayValue(signal), detail: detail,
                                         measurement: signal.value.map {
                                             .init(id: id, value: $0, unit: signal.unit, measuredAt: reply.receivedAt)
                                         })
                        }
                    } catch DiagnosticTransportError.negativeResponse(_, let code) {
                        rows.append(.init(label: read.definition.name, value: String(format: "Rejected (%02X)", code), detail: detail))
                        if ![0x11, 0x12, 0x31].contains(code) { throw DiagnosticTransportError.negativeResponse(service: 0x22, code: code) }
                    } catch {
                        rows.append(.init(label: read.definition.name, value: "Invalid reply", detail: detail))
                        throw error
                    }
                    completedReads += 1
                    save(note: completedReads < comparison.reads.count ? "Partial result" : nil)
                }
                message = "Read set complete."
            } catch is CancellationError {
                save(note: "Reading stopped.")
                message = "Reading stopped."
            } catch {
                save(note: error.localizedDescription)
                message = error.localizedDescription
                model.handleNativeFault(error, session: session, generation: generation)
            }
        }
    }

    nonisolated private static func displayValue(_ signal: DiagnosticDecodedSignal) -> String {
        guard let value = signal.value else { return "Unavailable" }
        switch signal.unit {
        case "mode", "status":
            return signal.enumerationLabel ?? String(format: "Unknown (0x%02X)", Int(signal.rawValue))
        case "kPa":
            let pressure = value.formatted(.number.precision(.fractionLength(1)))
            let bar = (value / 100).formatted(.number.precision(.fractionLength(2)))
            return "\(pressure) kPa · \(bar) bar"
        default:
            return "\(value.formatted()) \(signal.unit)"
        }
    }

    nonisolated private static func passiveRow(_ frame: CANFrame) -> DiagnosticSnapshot.Row? {
        guard !frame.isExtended, let uptime = frame.receivedUptime else { return nil }
        let seenAt = Date.now.addingTimeInterval(uptime - ProcessInfo.processInfo.systemUptime)
        let detail = "Latest CAN frame · \(timestamp(seenAt)) · \(hex(frame.payload))"
        switch (frame.messageID, frame.payload.count) {
        case (0x362, 8):
            let raw = frame.payload[6]
            let estimated = (Double(raw) * 0.064).formatted(.number.precision(.fractionLength(3)))
            let value = raw == 0 ? "Unavailable · Byte 6: 0" : "≈ \(estimated) V · Byte 6: \(raw)"
            return .init(label: "CAN 0x362 voltage estimate", value: value, detail: detail)
        case (0x368, 8):
            guard let broadcastDecoder, case .decoded(_, let signals) = broadcastDecoder.decode(frame),
                  let temperature = signals.first(where: { $0.definition.name == "CVTF_Temp" && !$0.isOutsideDeclaredRange }) else {
                return nil
            }
            return .init(label: "CAN 0x368 CVT fluid temperature", value: "\(temperature.value.formatted()) °C", detail: detail,
                         measurement: .init(id: "can.0x368.cvtf", value: temperature.value, unit: "°C", measuredAt: seenAt))
        case (0x0D3, 7), (0x0D3, 8):
            guard let broadcastDecoder, case .decoded(_, let signals) = broadcastDecoder.decode(frame),
                  let light = signals.first(where: { $0.definition.name == "Brake_Light" && !$0.isOutsideDeclaredRange }),
                  let pedal = signals.first(where: { $0.definition.name == "Brake_Pedal_On" && !$0.isOutsideDeclaredRange }) else {
                return nil
            }
            let value = "Light \(light.value == 1 ? "on" : "off") · Pedal \(pedal.value == 1 ? "on" : "off")"
            return .init(label: "CAN 0x0D3 brake flags", value: value, detail: detail)
        case (0x150, 2): return .init(label: "CAN 0x150 pressure fields", value: "\(frame.payload[0]), \(frame.payload[1]) (raw)", detail: detail)
        default: return nil
        }
    }

    nonisolated private static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    nonisolated private static func timestamp(_ date: Date) -> String {
        date.ISO8601Format(.iso8601.time(includingFractionalSeconds: true))
    }
}
