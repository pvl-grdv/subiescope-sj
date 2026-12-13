import AppKit
import SSMKit
import SwiftUI
import UniformTypeIdentifiers

struct DataMonitorView: View {
    @Environment(AppModel.self) private var model
    @Bindable var workspace: MonitorWorkspace
    @State private var review = false
    @State private var hover: Double?
    @State private var recent: [URL] = []

    private var live: Bool { workspace.mode == .live }
    private var trips: [MonitorRecording] { [workspace.primary, workspace.secondary].compactMap { $0 } }
    private var channels: [MonitorChannel] {
        if live { return model.monitorParameters.map(\.channel) }
        var seen = Set<String>()
        return trips.flatMap { $0.channels.map(\.channel) }.filter { seen.insert($0.id).inserted }
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            if !live && workspace.primary == nil {
                welcome
            } else {
                HStack(spacing: 0) {
                    MonitorChannelBrowser(workspace: workspace, available: channels)
                        .frame(width: 260)
                    Divider()
                    VStack(spacing: 0) {
                        if live {
                            LiveMonitorPanel(workspace: workspace)
                        } else {
                            tripHeader
                            Divider()
                            timeline
                            Divider()
                            recordingPlots
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .onAppear {
            if model.connection.isConnected && workspace.primary == nil && !workspace.isLoading { workspace.mode = .live }
            loadRecent()
        }
        .onChange(of: workspace.mode) { _, _ in
            hover = nil
            workspace.query = ""
            workspace.selectedOnly = false
        }
        .onChange(of: workspace.revision) { _, _ in hover = nil }
        .alert("Data Monitor", isPresented: Binding(get: { workspace.error != nil }, set: { if !$0 { workspace.error = nil } })) {
            Button("OK") { workspace.error = nil }
        } message: { Text(workspace.error ?? "") }
        .sheet(isPresented: $review) {
            MonitorSessionReview(workspace: workspace, trips: trips)
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Picker("Source", selection: $workspace.mode) {
                Text("Live").tag(MonitorWorkspace.Mode.live)
                Text("Recordings").tag(MonitorWorkspace.Mode.trips)
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
            Spacer()
            if workspace.isLoading {
                ProgressView().controlSize(.small)
                Button("Cancel") { workspace.cancel() }
            } else if !live {
                Button { choose(false) } label: { Label("Open Trip…", systemImage: "folder") }
                Button { choose(true) } label: { Label("Compare…", systemImage: "plus.rectangle.on.rectangle") }
                    .disabled(workspace.primary == nil)
                if workspace.primary != nil {
                    Menu {
                        if workspace.secondary != nil {
                            Button("Close Comparison") { workspace.clearComparison() }
                        }
                        Button("Close Recordings") { workspace.clear() }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Recording options")
                }
            } else {
                Button("Show Logger Selection") {
                    workspace.selectedLive = model.monitorParameters.filter { model.loggedIDs.contains($0.parameter) }.map(\.channel)
                }
                Button("Logger") { model.section = .logger }
            }
        }.padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func choose(_ compare: Bool) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText, .plainText] +
            ["log", "can", "candump", "ssif"].compactMap { UTType(filenameExtension: $0) }
        panel.directoryURL = workspace.urlA?.deletingLastPathComponent() ?? model.logsFolder
        panel.message = "Select a trip CSV, Forester CAN log or SSM4 .SSIF with its .SDCI and .SDTI files."
        if panel.runModal() == .OK, let url = panel.url { model.openMonitor(url, compare: compare) }
    }

    private func loadRecent() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: model.logsFolder,
                    includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])) ?? []
        recent = Array(urls.filter { ["can", "log", "csv", "ssif", "candump"].contains($0.pathExtension.lowercased()) }
            .sorted { lhs, rhs in
                let a = try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                let b = try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                return (a ?? .distantPast) > (b ?? .distantPast)
            }.prefix(4))
    }

    private var welcome: some View {
        VStack(spacing: 12) {
            Image(systemName: "chart.xyaxis.line").font(.system(size: 42, weight: .light)).foregroundStyle(.tint)
            Text(workspace.isLoading ? "Reading measurements…" : "Compare recorded trips").font(.title2.bold())
            Text("Choose channels from a trip CSV, Forester CAN log or SSM4 recording.\nAdd a second trip to compare the same channels by elapsed time.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            if !workspace.isLoading {
                Button("Open Trip…") { choose(false) }.buttonStyle(.borderedProminent).controlSize(.large)
                if !recent.isEmpty {
                    VStack(alignment: .leading, spacing: 9) {
                        Text("Recent recordings").font(.headline)
                        ForEach(recent, id: \.self) { url in
                            Button { model.openMonitor(url) } label: {
                                Label(url.lastPathComponent, systemImage: "doc.text").lineLimit(1).truncationMode(.middle)
                            }.buttonStyle(.link).help(url.path)
                        }
                    }.padding(.top, 10)
                }
            }
        }.padding(30).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var tripHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(trips.indices, id: \.self) { i in
                let trip = trips[i]
                HStack {
                    Text(i == 0 ? "A" : "B").font(.caption.bold()).foregroundStyle(i == 0 ? Color.blue : .orange)
                    Text(trip.name).font(.headline).lineLimit(1).truncationMode(.middle)
                        .help((i == 0 ? workspace.urlA : workspace.urlB)?.path ?? trip.name)
                    Spacer()
                    Text("\(trip.channels.count) channels · \(monitorTime(trip.duration))")
                        .monospacedDigit().foregroundStyle(.secondary)
                    if i == 1 {
                        Button { workspace.clearComparison() } label: { Image(systemName: "xmark.circle") }
                            .buttonStyle(.plain).accessibilityLabel("Close comparison")
                    }
                }
            }
            if let warning = trips.flatMap(\.warnings).first {
                Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).lineLimit(2).help(warning)
            }
            HStack {
                if let a = workspace.primary, let b = workspace.secondary {
                    let shared = Set(a.sharedIDs(with: b))
                    Button("\(shared.count) matching channels") {
                        workspace.selectedTrips = a.channels.filter { shared.contains($0.id) }.map(\.channel)
                        workspace.selectedOnly = true
                        workspace.query = ""
                    }.buttonStyle(.link).disabled(shared.isEmpty)
                    .help("Select the channels present in both recordings")
                }
                if trips.contains(where: { !$0.pairs.isEmpty || !$0.rejected.isEmpty || !$0.warnings.isEmpty }) {
                    Button { review = true } label: {
                        Text("\(trips.flatMap(\.pairs).count) CAN pairs · \(trips.flatMap(\.rejected).count) refusals")
                    }.buttonStyle(.link)
                }
            }
        }.font(.callout).padding(.horizontal, 16).padding(.vertical, 9)
    }

    private var timeline: some View {
        VStack(spacing: 6) {
            HStack {
                Text(monitorTime(hover ?? workspace.focus)).monospacedDigit().fontWeight(.medium)
                Slider(value: $workspace.focus, in: 0...max(workspace.duration, 0.001)) { Text("Elapsed time") }
                    .labelsHidden().disabled(workspace.duration == 0)
                Picker("Zoom", selection: $workspace.zoom) {
                    Text("Fit").tag(1)
                    Text("4×").tag(4)
                    Text("16×").tag(16)
                }.labelsHidden().fixedSize()
                Button(workspace.marker == nil ? "Set Start" : "Clear Range") {
                    workspace.marker = workspace.marker == nil ? workspace.focus : nil
                }.help("Set the first cursor, then drag the second to measure an interval.")
            }
            if let marker = workspace.marker {
                Text("Start \(monitorTime(marker))   •   End \(monitorTime(workspace.focus))   •   Δ \(monitorTime(abs(marker - workspace.focus)))")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }.padding(.horizontal, 16).padding(.vertical, 7)
    }

    private var recordingPlots: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(workspace.selectedTrips) { channel in
                    MonitorPlot(channel: channel,
                                first: workspace.primary?.channels.first { $0.id == channel.id },
                                second: workspace.secondary?.channels.first { $0.id == channel.id },
                                comparing: workspace.secondary != nil, range: workspace.visible,
                                cursor: hover ?? workspace.focus, marker: workspace.marker, end: workspace.focus,
                                hover: $hover, seek: { workspace.focus = $0 },
                                remove: { workspace.select(channel, enabled: false) })
                    Divider()
                }
            }
        }
        .overlay {
            if workspace.selectedTrips.isEmpty {
                ContentUnavailableView("Choose channels", systemImage: "chart.xyaxis.line",
                    description: Text("Select measurements on the left or load a channel set."))
            }
        }
    }
}

func monitorTime(_ time: Double) -> String { String(format: "%.3f s", time) }
