import AppKit
import SSMKit
import SwiftUI

@MainActor
struct ForesterSJModuleRecordingView: View {
    @Environment(AppModel.self) private var model
    @Environment(DiagnosticWorkspace.self) private var workspace
    @Environment(SSM4ReferenceSource.self) private var source
    @Environment(\.openSettings) private var openSettings
    @State private var selectedFamily: String?
    @State private var work: Task<Void, Never>?
    @State private var cancellation: ForesterSJReadCapture.Cancellation?
    @State private var progress: String?
    @State private var results: [ForesterSJReadCapture.Result] = []
    @State private var files: (frames: URL, events: URL)?
    @State private var showResponses = false

    private var unavailableReason: String? {
        if workspace.isShowingSaved { return "Return to the current session before recording." }
        if source.isLoading { return "Wait for the diagnostic catalog to load." }
        if source.selection?.profile == nil || source.selection?.installation == nil {
            return "Choose the local Forester MY2017 SSM4 XML in Settings."
        }
        if !model.connection.isConnected || model.activePassiveProfile != .foresterSJ || model.mixedCANTransport == nil {
            return "Connect OpenPort 2.0 using the Forester SJ profile."
        }
        if !source.matchesVIN(model.obdInfo?.vin) { return "The selected profile does not match the connected vehicle." }
        if model.isRecording { return "Stop the current recording before starting a read set." }
        if !model.canPrepareModuleRecording { return "Wait for the OpenPort session to become available." }
        return nil
    }

    var body: some View {
        let sets = source.selection?.catalog.foresterSJReadSets ?? []
        let selected = sets.first { $0.family == selectedFamily } ?? sets.first
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("CAN Read Sets").font(.title2.bold())
                Text("Record the selected diagnostic reads and raw CAN into two companion files.")
                    .foregroundStyle(.secondary)

                if let selected {
                    Picker("Block", selection: Binding(get: { selected.family }, set: { selectedFamily = $0 })) {
                        ForEach(sets) { set in Text("\(set.title) · \(set.family)").tag(set.family) }
                    }
                    .frame(maxWidth: 400, alignment: .leading)
                    .disabled(work != nil)

                    Text(selected.reads.map(\.definition.name).joined(separator: " · "))
                        .font(.callout).foregroundStyle(.secondary)
                    if sets.count < 15 {
                        Text("Read sets available in this catalog: \(sets.count) of 15.")
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        if work != nil {
                            ProgressView().controlSize(.small)
                            Button("Stop", action: stop)
                        } else {
                            Button("Record Selected Block") { record([selected]) }
                                .buttonStyle(.borderedProminent)
                            Button("Record All 15 Blocks") { record(sets) }
                                .disabled(sets.count != 15)
                        }
                    }
                    .disabled(work == nil && unavailableReason != nil)
                } else if source.selection?.profile != nil && !source.isLoading {
                    Text("This catalog has no matching Forester SJ read sets.").foregroundStyle(.secondary)
                }

                if work == nil {
                    if let unavailableReason {
                        Text(unavailableReason).foregroundStyle(.secondary)
                    } else if selected != nil {
                        Text("Park with the ignition on before recording.").foregroundStyle(.secondary)
                    }
                }
                if source.selection?.installation == nil {
                    Button("Open Diagnostic Data Settings…") {
                        workspace.settingsTab = .definitions
                        openSettings()
                    }
                }
                if let progress { Text(progress).textSelection(.enabled) }
                if let files, work == nil {
                    Button("Show Recording in Finder", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([files.frames, files.events])
                    }
                    Text(files.frames.lastPathComponent)
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if !results.isEmpty { responses }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onDisappear { stop() }
        .onChange(of: model.connectionGeneration) { stop() }
        .onChange(of: source.selection?.id) { stop() }
        .onChange(of: source.isLoading) { if source.isLoading { stop() } }
        .onChange(of: workspace.isShowingSaved) { if workspace.isShowingSaved { stop() } }
    }

    private var responses: some View {
        DisclosureGroup("Read Results (\(results.count))", isExpanded: $showResponses) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(results.enumerated()), id: \.offset) { _, result in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(responseTitle(result)).font(.callout.weight(.medium))
                        Text(result.text).foregroundStyle(.secondary).textSelection(.enabled)
                        if let reply = result.reply {
                            Text(reply.payload.map { String(format: "%02X", Int($0)) }.joined(separator: " "))
                                .font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.top, 8)
        }
    }

    private var recordingSummary: String {
        let readCount = results.filter { $0.status == "read" }.count
        let skippedCount = results.filter { $0.status == "skipped" }.count
        let unsupportedCount = results.filter { $0.status == "unsupported" }.count
        var summary = "Recording saved. Readings: \(readCount)."
        if skippedCount > 0 { summary += " Blocks skipped: \(skippedCount)." }
        if unsupportedCount > 0 { summary += " Reads unsupported: \(unsupportedCount)." }
        return summary
    }

    private func responseTitle(_ result: ForesterSJReadCapture.Result) -> String {
        guard let did = result.did else { return result.title }
        return "\(result.family) · \(result.title) · \(String(format: "%04X", Int(did)))"
    }

    private func stop() {
        cancellation?.cancel()
        work?.cancel()
    }

    private func record(_ sets: [ForesterSJReadSet]) {
        guard work == nil, unavailableReason == nil, !sets.isEmpty,
              let selection = source.selection, let installation = selection.installation, let profile = selection.profile,
              let session = model.obdSession, let client = session.client as? DiagnosticOBDClient else { return }
        let cancellation = ForesterSJReadCapture.Cancellation()
        do {
            try model.prepareModuleRecording(cancellation)
        } catch {
            progress = error.localizedDescription
            return
        }
        self.cancellation = cancellation
        let generation = model.connectionGeneration
        let knownVIN = model.obdInfo?.vin
        progress = "Preparing OpenPort…"
        results = []
        files = nil
        showResponses = false

        work = Task {
            let (updates, continuation) = AsyncStream.makeStream(of: ForesterSJReadCapture.Result.self)
            let relay = Task { @MainActor in
                for await result in updates {
                    results.append(result)
                    progress = "\(responseTitle(result)) · \(result.text)"
                }
            }

            var summary: String? = nil
            var fault: String?
            do {
                // Drain any desktop polling already queued before opening recording files.
                try await session.run { _ in }
                try Task.checkCancellation()
                guard model.connectionGeneration == generation, source.selection?.id == selection.id else {
                    throw CancellationError()
                }
                let capture = try model.startModuleRecording(cancellation)
                files = (frames: capture.framesURL, events: capture.eventsURL)
                progress = "Recording and verifying the vehicle…"
                try await withTaskCancellationHandler {
                    try await session.run { _ in
                        try ForesterSJReadCapture.run(sets: sets, client: client, capture: capture, matchesVIN: { vin in
                            installation.profiles(matchingVIN: vin).contains { $0.id == profile.id }
                        }, knownVIN: knownVIN, cancellation: cancellation, report: { result in
                            _ = continuation.yield(result)
                        })
                    }
                } onCancel: {
                    cancellation.cancel()
                }
            } catch is CancellationError {
                summary = files == nil ? "Recording stopped." : "Recording stopped. Files saved."
            } catch {
                fault = error.localizedDescription
                summary = error.localizedDescription
                model.handleNativeFault(error, session: session, generation: generation)
                if files != nil, model.connectionGeneration == generation, model.obdSession === session {
                    model.pauseDiagnosticPolling(error)
                }
            }
            do { try model.finishModuleRecording(cancellation, fault: fault) }
            catch { summary = "Could not finish the CAN capture: \(error.localizedDescription)" }
            continuation.finish()
            await relay.value
            progress = summary ?? recordingSummary
            showResponses = !results.isEmpty
            self.cancellation = nil
            work = nil
        }
    }
}
