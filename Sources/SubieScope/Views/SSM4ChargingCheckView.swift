import AppKit
import SSMKit
import SwiftUI

struct SSM4ChargingCheckView: View {
    @Environment(AppModel.self) private var model
    @Environment(DiagnosticWorkspace.self) private var workspace
    @Environment(SSM4ReferenceSource.self) private var source
    @Environment(\.openSettings) private var openSettings
    let check: SSM4ChargingCheck?

    @State private var task: Task<Void, Never>?
    @State private var entries: [Entry] = []
    @State private var measuredAt: Date?
    @State private var measuredGeneration: UInt64?
    @State private var measuredSourceID: UUID?
    @State private var supplyVoltage: Double?
    @State private var ssmID: String?
    @State private var message: String?

    private struct Entry {
        let channel: SSM4ChargingCheck.Channel
        let reply: DiagnosticReply
        let outcome: SSM4ChargingCheck.Channel.Outcome
        var name: String { channel.definition.name }
        var raw: String { SSM4ChargingCheckView.hex(reply.payload) }

        func value(includingUnit: Bool = true) -> String {
            switch outcome {
            case .value(let signal):
                if let label = signal.enumerationLabel { return label }
                if signal.unit == "mode" { return String(format: "Unknown mode %02llX", signal.rawValue) }
                guard let value = signal.value else { return "Unavailable" }
                let number = value.formatted(.number.precision(.fractionLength(0...3)))
                return includingUnit && !signal.unit.isEmpty ? "\(number) \(signal.unit)" : number
            case .rejected(let code):
                return String(format: "Rejected (%02X)", code)
            case .invalidReply(let reason):
                return reason
            }
        }
    }

    private struct ParameterRow: Identifiable {
        let channel: SSM4ChargingCheck.Channel
        let entry: Entry?
        let defaultValue: String
        var id: UInt16 { channel.id }
        var name: String { channel.definition.name }
        var unit: String { channel.definition.signals.first?.unit ?? "" }
        var value: String { entry?.value(includingUnit: false) ?? defaultValue }
        var reply: String { entry?.raw ?? "" }
    }

    private var diagnosticClient: DiagnosticOBDClient? {
        guard let check, let client = model.obdSession?.client as? DiagnosticOBDClient,
              client.transport is J2534DiagnosticTransport, client.endpoint == check.target.endpoint else { return nil }
        return client
    }

    private var unavailableReason: String? {
        if workspace.isShowingSaved { return "Return to the current session before reading." }
        if source.isLoading { return "Wait for the SSM4 data to finish loading." }
        guard check != nil else {
            if source.selection == nil { return "Choose SSM4 data in Settings to see the charging parameters." }
            return "This check requires the regional XML tables for a supported Forester engine."
        }
        if !model.connection.isConnected || diagnosticClient == nil {
            return "Connect to the vehicle using OpenPort 2.0 to read."
        }
        if let vin = model.obdInfo?.vin, let selection = source.selection,
           let installation = selection.installation, let profile = selection.profile,
           !installation.profiles(matchingVIN: vin).contains(where: { $0.id == profile.id }) {
            return "The connected vehicle does not match the selected profile."
        }
        if model.isRecording { return "Stop the recording before reading." }
        return nil
    }

    private var showsCurrentRead: Bool {
        measuredAt != nil && measuredGeneration == model.connectionGeneration &&
            measuredSourceID == source.selection?.id && !workspace.isShowingSaved
    }

    private var restoredReport: DiagnosticSnapshot.Report? {
        workspace.displayed?.reports.first { $0.section == .checks && $0.id == "battery-and-charging" }
    }

    private var excludedReports: Set<String> {
        Set([DCMFactoryModeCheck.reportID] + ForesterSJComparison.Kind.allCases.map(\.reportID))
    }

    private var voltages: [DiagnosticSnapshot.Measurement] {
        [SSM4ChargingCheck.VoltageSource.openPort.measurement(supplyVoltage)].compactMap { $0 }
            + entries.compactMap { $0.channel.voltageMeasurement(from: $0.outcome) }
    }

    private var rows: [ParameterRow] {
        guard let check else { return [] }
        let channels = [SSM4ChargingCheck.engineVoltage] + check.channels
        // A snapshot from another session never appears in this live parameter table.
        return channels.map { channel in
            let entry = showsCurrentRead ? entries.first { $0.channel.id == channel.id } : nil
            let voltageUnsupported = channel.id == SSM4ChargingCheck.engineVoltage.id &&
                model.connection.isConnected && diagnosticClient != nil &&
                model.obdInfo?.supportedPIDs.contains(0x42) == false
            return ParameterRow(channel: channel, entry: entry,
                                defaultValue: voltageUnsupported ? "Not reported" : "Not measured")
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Battery & Charging").font(.title2.bold())
                Text("Park the vehicle before reading. Values come from the adapter and engine ECU.")
                    .foregroundStyle(.secondary)

                if let unavailableReason {
                    Label(unavailableReason, systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
                if source.selection == nil {
                    Button("Open Diagnostic Data Settings…") {
                        workspace.settingsTab = .definitions
                        openSettings()
                    }
                }

                if showsCurrentRead {
                    ChargingVoltageGauges(measurements: voltages)
                }

                if restoredReport != nil, !showsCurrentRead {
                    DiagnosticReportsView(snapshot: workspace.displayed, section: .checks, excluding: excludedReports)
                    if !rows.isEmpty && !workspace.isShowingSaved {
                        DisclosureGroup("Check parameters") { parameterTable }
                    }
                } else {
                    if !rows.isEmpty { parameterTable }
                    if showsCurrentRead { liveStatus }
                    if restoredReport != nil && entries.isEmpty {
                        DiagnosticReportsView(snapshot: workspace.displayed, section: .checks, excluding: excludedReports)
                    }
                }
                if check != nil || restoredReport != nil { readControls }
                if workspace.isShowingSaved && restoredReport == nil {
                    DiagnosticReportsView(snapshot: workspace.displayed, section: .checks, excluding: excludedReports)
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onDisappear { task?.cancel() }
        .onChange(of: model.connectionGeneration) { task?.cancel() }
        .onChange(of: source.selection?.id) { task?.cancel() }
        .onChange(of: source.isLoading) {
            if source.isLoading { task?.cancel() }
        }
        .onChange(of: workspace.isShowingSaved) {
            if workspace.isShowingSaved { task?.cancel() }
        }
    }

    private var parameterTable: some View {
        Table(rows) {
            TableColumn("Parameter", value: \.name)
            TableColumn("Unit", value: \.unit).width(55)
            TableColumn("Value", value: \.value)
            TableColumn("ECU reply", value: \.reply).width(min: 80, ideal: 135)
        }
        .frame(height: min(320, CGFloat(rows.count + 2) * 25))
    }

    private var liveStatus: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                if let ssmID { Text("ECU 12002 (\(ssmID))").monospacedDigit() }
                if let measuredAt { Text(measuredAt.formatted()).foregroundStyle(.secondary) }
            }
            if let message { Text(message).foregroundStyle(.secondary).textSelection(.enabled) }
        }
    }

    private var readControls: some View {
        HStack {
            if check != nil, !workspace.isShowingSaved {
                if let task {
                    ProgressView().controlSize(.small)
                    Button("Stop") { task.cancel() }
                } else {
                    Button("Read Once", action: read).buttonStyle(.borderedProminent)
                        .disabled(unavailableReason != nil)
                }
            }
            Button("Copy Results", action: copyResults)
                .disabled((!showsCurrentRead || entries.isEmpty) && restoredReport == nil)
        }
    }

    private func read() {
        guard task == nil, unavailableReason == nil, let check,
              let session = model.obdSession, let client = diagnosticClient else { return }
        let generation = model.connectionGeneration
        let sourceID = source.selection?.id
        let context = workspace.context(model: model, source: source)
        // Forester connections skip the PID inventory. Check the optional ECM voltage last so
        // the factory readings are already saved if this ECU stays silent for PID 42.
        let voltageSupported = model.obdInfo?.supportedPIDs.contains(0x42)
        let reads = check.channels + (voltageSupported == false ? [] : [SSM4ChargingCheck.engineVoltage])
        entries = []
        measuredAt = .now
        measuredGeneration = generation
        measuredSourceID = sourceID
        supplyVoltage = nil
        ssmID = nil
        message = "Identifying the engine ECU…"
        task = Task {
            defer { task = nil }
            var supply = SSM4SupplyMonitor()

            @MainActor
            func recordResults(note: String?) {
                guard let last = entries.last else { return }
                var reportRows: [DiagnosticSnapshot.Row] = []
                if let supplyVoltage {
                    reportRows.append(.init(label: "OpenPort supply", value: String(format: "%.3f V", supplyVoltage),
                                            block: .unassigned,
                                            measurement: SSM4ChargingCheck.VoltageSource.openPort.measurement(supplyVoltage)))
                }
                if let ssmID {
                    reportRows.append(.init(label: "Engine ECU 12002", value: ssmID, detail: "CAN 7E0/7E8"))
                }
                reportRows += entries.map { entry in
                    .init(label: entry.name, value: entry.value(),
                          detail: "\(entry.reply.receivedAt.ISO8601Format()) · \(entry.raw)",
                          measurement: entry.channel.voltageMeasurement(from: entry.outcome))
                }
                workspace.record(.init(id: "battery-and-charging", section: .checks,
                                       title: "Battery & Charging", capturedAt: last.reply.receivedAt,
                                       rows: reportRows, note: note, block: .init(endpoint: check.target.endpoint, name: "Engine")),
                                 context: context)
            }

            do {
                let (voltage, identity) = try await session.run { _ in
                    let voltage = try client.identificationVoltage()
                    try supply.check(voltage)
                    return (voltage, try client.identifySSM4(check.target))
                }
                try validateConnection(session, generation: generation, sourceID: sourceID)
                supplyVoltage = voltage
                guard let bytes = check.engineIdentity(from: identity) else {
                    message = "The engine ECU did not identify as family 12002."
                    return
                }
                ssmID = Self.hex(bytes)
                for channel in reads {
                    try validateConnection(session, generation: generation, sourceID: sourceID)
                    message = "Reading \(channel.definition.name)…"
                    let reply = try await session.run { _ in
                        try supply.check(client.identificationVoltage())
                        return try client.request(channel.definition.request, endpoint: check.target.endpoint,
                                                  timeout: client.requestTimeout)
                    }
                    try validateConnection(session, generation: generation, sourceID: sourceID)
                    entries.append(.init(channel: channel, reply: reply, outcome: channel.interpret(reply)))
                    recordResults(note: entries.count == reads.count ? nil : "Partial result")
                }
                message = "Checked \(entries.count) parameters."
            } catch is CancellationError {
                message = "Reading stopped."
                recordResults(note: message)
            } catch {
                message = error.localizedDescription
                recordResults(note: message)
                model.handleNativeFault(error, session: session, generation: generation)
            }
        }
    }

    private func validateConnection(_ session: OBDSession, generation: UInt64, sourceID: UUID?) throws {
        try Task.checkCancellation()
        guard model.obdSession === session, model.connectionGeneration == generation,
              sourceID == source.selection?.id, !source.isLoading, model.connection.isConnected,
              !model.isRecording, !workspace.isShowingSaved else { throw CancellationError() }
    }

    private func copyResults() {
        if !showsCurrentRead || entries.isEmpty {
            guard let snapshot = workspace.displayed, let report = restoredReport else { return }
            let heading = "\(report.title) — \(report.capturedAt.ISO8601Format()) · \(snapshot.vehicle.displayName)"
            let rows = report.rows.map { row in
                [row.label, row.value, row.detail].compactMap { $0 }.joined(separator: "  ")
            }
            copy(([heading] + rows + [report.note].compactMap { $0 }).joined(separator: "\n"))
            return
        }
        let rows = entries.map { "\($0.reply.receivedAt.ISO8601Format())  \($0.name)  \($0.value())  \($0.raw)" }
        let headers = [
            measuredAt.map { "Battery & Charging — \($0.ISO8601Format())" },
            ssmID.map { "ECU 12002 (\($0)), CAN 7E0/7E8" },
            supplyVoltage.map { String(format: "OP2 supply: %.3f V", $0) }
        ].compactMap { $0 }
        let text = (headers + rows + [message].compactMap { $0 }).joined(separator: "\n")
        copy(text)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    nonisolated private static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
