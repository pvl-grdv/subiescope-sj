import SSMKit
import SwiftUI

struct MonitorChannelBrowser: View {
    @Bindable var workspace: MonitorWorkspace
    let available: [MonitorChannel]
    @State private var saving = false
    @State private var name = ""
    @State private var editID: UUID?
    @State private var saveError: String?
    @State private var deleting: MonitorPresets.Preset?

    private var rows: [MonitorChannel] {
        let input = workspace.selectedOnly ? workspace.selected : available
        let query = workspace.query.trimmingCharacters(in: .whitespaces)
        return input.filter { query.isEmpty || "\($0.name) \($0.group) \($0.unit)".localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 9) {
                TextField("Search channels, ECU or unit", text: $workspace.query)
                    .textFieldStyle(.roundedBorder)
                Picker("Channels", selection: $workspace.selectedOnly) {
                    Text("All (\(available.count))").tag(false)
                    Text("Selected (\(workspace.selected.count))").tag(true)
                }.labelsHidden().pickerStyle(.segmented)
            }.padding(10)
            Divider()
            List(rows) { channel in
                Toggle(isOn: Binding(get: { workspace.selected.contains { $0.id == channel.id } },
                                     set: { workspace.select(channel, enabled: $0) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(channel.name).lineLimit(2)
                        Text([channel.group, channel.unit].filter { !$0.isEmpty }.joined(separator: " · "))
                            .lineLimit(1).foregroundStyle(.secondary).font(.caption)
                    }
                }
                .toggleStyle(.checkbox).help("\(channel.name) — \(channel.group) \(channel.unit)")
                .padding(.vertical, 2)
            }.listStyle(.inset)
            Divider()
            HStack {
                Menu {
                    Button("Save Selection…") { startSaving(nil) }.disabled(workspace.selected.isEmpty)
                    if !workspace.presets.items.isEmpty {
                        Divider()
                        ForEach(workspace.presets.items) { item in
                            Button("\(item.name) (\(item.channels.count))") {
                                workspace.selected = item.channels
                                workspace.query = ""
                                workspace.selectedOnly = true
                            }
                        }
                        Divider()
                        Menu("Replace with Selection") {
                            ForEach(workspace.presets.items) { item in
                                Button(item.name) { startSaving(item) }
                            }
                        }.disabled(workspace.selected.isEmpty)
                        Menu("Delete Set") {
                            ForEach(workspace.presets.items) { item in
                                Button(item.name, role: .destructive) { deleting = item }
                            }
                        }
                    }
                } label: { Label("Channel Sets", systemImage: "square.stack") }
                Button("Clear") { workspace.selected = []; workspace.selectedOnly = false }
                    .disabled(workspace.selected.isEmpty)
            }.padding(10)
        }
        .sheet(isPresented: $saving) {
            VStack(alignment: .leading, spacing: 12) {
                Text(editID == nil ? "Save Channel Set" : "Replace Channel Set").font(.headline)
                TextField("Set name", text: $name)
                Text("\(workspace.selected.count) channels • Saved on this Mac").foregroundStyle(.secondary)
                if let saveError { Text(saveError).foregroundStyle(.red) }
                HStack {
                    Spacer()
                    Button("Cancel") { saving = false }.keyboardShortcut(.cancelAction)
                    Button(editID == nil ? "Save" : "Replace") {
                        do {
                            try workspace.save(name, replacing: editID)
                            saving = false
                        } catch { saveError = error.localizedDescription }
                    }.keyboardShortcut(.defaultAction)
                }
            }.padding(20).frame(width: 360)
        }
        .confirmationDialog("Delete \(deleting?.name ?? "channel set")?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { item in
            Button("Delete", role: .destructive) { workspace.remove(item.id) }
        }
    }

    private func startSaving(_ item: MonitorPresets.Preset?) {
        name = item?.name ?? ""
        editID = item?.id
        saveError = nil
        saving = true
    }
}

struct LiveMonitorPanel: View {
    @Environment(AppModel.self) private var model
    @Bindable var workspace: MonitorWorkspace
    @State private var samples: [String: MonitorSeries] = [:]
    @State private var now = 0.0
    @State private var hover: Double?

    var body: some View {
        let entries = model.monitorParameters
        let ids = Set(entries.filter { item in workspace.selectedLive.contains { $0.id == item.channel.id } }.map(\.parameter))
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.isPlayingBack ? "CSV playback" : model.isDemo ? "Demo Car" :
                         model.connection.isConnected ? "Live • Last 60 seconds" : "Offline").font(.headline)
                    Text("Shows observed samples. Use Logger to choose what to record.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !model.isPlayingBack {
                    Button("Add to Logger") { model.loggedIDs.formUnion(ids) }
                        .disabled(ids.isEmpty || model.isRecording || model.moduleRecordingInProgress ||
                                  (model.connection.isConnected && !model.isDemo && model.activePassiveProfile == nil))
                        .help("Include these channels in Logger. Forester diagnostic logging begins when you start recording.")
                }
            }.padding(12)
            if let error = model.pollError { Text(error).foregroundStyle(.orange).padding(.horizontal) }
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(workspace.selectedLive) { channel in
                        MonitorPlot(channel: channel, first: samples[channel.id], second: nil,
                                    comparing: false, range: max(0, now - 60)...max(1, now), cursor: hover ?? now,
                                    marker: nil, end: now, hover: $hover, seek: nil,
                                    remove: { workspace.select(channel, enabled: false) })
                        Divider()
                    }
                }
            }.overlay {
                if workspace.selectedLive.isEmpty {
                    ContentUnavailableView("Choose channels", systemImage: "waveform.path.ecg",
                        description: Text("Select readings or show the current Logger selection."))
                }
            }
        }
        .onAppear {
            if workspace.selectedLive.isEmpty {
                workspace.selectedLive = Array(entries.filter { model.dashboardIDs.contains($0.parameter) }.prefix(3).map(\.channel))
            }
        }
        .task(id: workspace.selectedLive.map(\.id)) {
            while !Task.isCancelled {
                refresh()
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
    }

    private func refresh() {
        guard model.connection.isConnected || model.isPlayingBack else { samples = [:]; now = 0; return }
        now = model.isPlayingBack ? model.playback?.playhead ?? 0 : model.monitorElapsed
        let parameters = model.monitorParameters
        var current: [String: MonitorSeries] = [:]
        for channel in workspace.selectedLive {
            guard let id = parameters.first(where: { $0.channel.id == channel.id })?.parameter else { continue }
            let values = (model.history[id] ?? []).filter { $0.t >= now - 60 && $0.t <= now }.map {
                MonitorPoint(time: $0.t, value: $0.value)
            }
            current[channel.id] = MonitorSeries(channel: channel, points: values)
        }
        samples = current
    }
}
