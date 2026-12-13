import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct LogFile: Identifiable, Hashable {
    var id: URL { url }
    let url: URL
    let date: Date
    let size: Int

    var isCANOnly: Bool { url.lastPathComponent.hasSuffix(".can.log") }

    var canCaptureURL: URL? {
        if isCANOnly { return url }
        let companion = url.deletingPathExtension().appendingPathExtension("can.log")
        return FileManager.default.fileExists(atPath: companion.path) ? companion : nil
    }
}

struct LogsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var files: [LogFile] = []
    @State private var selection: LogFile?
    @State private var confirmDelete: LogFile?

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(files, selection: $selection) { file in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.url.lastPathComponent).lineLimit(1)
                        Text("\(file.date.formatted(date: .abbreviated, time: .shortened)) · \(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .tag(file)
                    .contextMenu {
                        Button("Open in New Window") { openWindow(id: "recording", value: file.url) }
                        Button("Open in Data Monitor") { model.openMonitor(file.url) }
                        if model.monitor.primary != nil {
                            Button("Compare in Data Monitor") { model.openMonitor(file.url, compare: true) }
                        }
                        if let url = file.canCaptureURL, !file.isCANOnly {
                            Button("Open CAN Capture") { openRecording(url, in: model) }
                            Button("Open CAN Capture in New Window") { openWindow(id: "recording", value: url) }
                        }
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
                        Button("Open With Default App") { NSWorkspace.shared.open(file.url) }
                        Divider()
                        Button("Move to Trash", role: .destructive) { confirmDelete = file }
                    }
                }
                .overlay {
                    if files.isEmpty {
                        ContentUnavailableView("No logs yet", systemImage: "doc.text",
                                               description: Text("Recordings are saved to\n\(model.logsFolder.path)"))
                    }
                }
                Divider()
                HStack {
                    Button {
                        try? FileManager.default.createDirectory(at: model.logsFolder, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(model.logsFolder)
                    } label: {
                        Label("Open Folder", systemImage: "folder")
                    }
                    Button {
                        openLogPanel(model)
                    } label: {
                        Label("Open…", systemImage: "doc.badge.plus")
                    }
                    .help("Open a CSV log or a CAN recording (⌘O)")
                    Spacer()
                    Button { reload() } label: { Image(systemName: "arrow.clockwise") }
                        .help("Reload")
                }
                .buttonStyle(.borderless)
                .padding(8)
                Divider()
                if let url = selection?.canCaptureURL, selection?.isCANOnly == false {
                    HStack {
                        Button("CSV", systemImage: "tablecells") {
                            if let selection { openRecording(selection.url, in: model) }
                        }
                        .disabled(model.selectedCANCapture == nil)
                        Button("CAN", systemImage: "waveform") { openRecording(url, in: model) }
                            .disabled(model.selectedCANCapture == url)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                }
                OpenPortCardPreparation()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
            }
            .frame(width: 250)
            Divider()

            Group {
                if let url = model.selectedCANCapture {
                    CANCaptureView(initialURL: url)
                        .id(url)
                } else if let playback = model.playback {
                    LogViewerView(playback: playback, workspace: model)
                        .id(playback.url)
                } else if let error = model.playbackError {
                    ContentUnavailableView("Could not open the log", systemImage: "exclamationmark.triangle", description: Text(error))
                } else {
                    ContentUnavailableView("Select a log", systemImage: "chart.xyaxis.line",
                                           description: Text("Select or open a CSV log or CAN recording."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            reload()
            synchronizeSelection()
        }
        .onChange(of: model.selectedCANCapture) { synchronizeSelection() }
        .onChange(of: model.playback?.url) { synchronizeSelection() }
        .onChange(of: selection) { _, file in
            if let file, file.url != model.recordingListURL {
                openRecording(file.url, in: model)
            }
        }
        .onChange(of: model.isRecording) { _, _ in reload() }
        .confirmationDialog("Move \(confirmDelete?.url.lastPathComponent ?? "") to the Trash?",
                            isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })) {
            Button("Move to Trash", role: .destructive) {
                if let file = confirmDelete {
                    try? FileManager.default.trashItem(at: file.url, resultingItemURL: nil)
                    if selection == file { selection = nil }
                    reload()
                }
            }
        }
    }

    private func reload() {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: model.logsFolder, includingPropertiesForKeys: keys)) ?? []
        let csv = urls.filter { $0.pathExtension.lowercased() == "csv" }
        let companions = Set(csv.map { $0.deletingPathExtension().appendingPathExtension("can.log") })
        let rawOnly = urls.filter { $0.lastPathComponent.hasSuffix(".can.log") && !companions.contains($0) }
        files = (csv + rawOnly).map { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            return LogFile(url: url, date: values?.contentModificationDate ?? .distantPast, size: values?.fileSize ?? 0)
        }
        .sorted { $0.date > $1.date }
    }

    private func synchronizeSelection() {
        if let url = model.recordingListURL {
            selection = files.first { $0.url == url }
        }
    }
}

enum RecordingFormat {
    case csv, can

    init?(url: URL) {
        switch url.pathExtension.lowercased() {
        case "csv": self = .csv
        case "log", "candump", "can": self = .can
        case "txt":
            // Existing plain-text CSV exports still route to the CSV viewer.
            let hasSecurityAccess = url.startAccessingSecurityScopedResource()
            defer { if hasSecurityAccess { url.stopAccessingSecurityScopedResource() } }
            let handle = try? FileHandle(forReadingFrom: url)
            defer { try? handle?.close() }
            let header = (try? handle?.read(upToCount: 4096)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            let isCandump = header.split(whereSeparator: \.isNewline).contains {
                let fields = $0.split(whereSeparator: \.isWhitespace)
                return fields.count == 3 && fields[0].hasPrefix("(") && fields[2].contains("#")
            }
            self = isCandump ? .can : .csv
        default: return nil
        }
    }
}

@MainActor
private extension AppModel {
    var recordingListURL: URL? {
        if let capture = selectedCANCapture {
            if capture.lastPathComponent.hasSuffix(".can.log") {
                let companion = capture.deletingPathExtension().deletingPathExtension().appendingPathExtension("csv")
                if FileManager.default.fileExists(atPath: companion.path) { return companion }
            }
            return capture
        }
        return playback?.url
    }
}

@MainActor
func openRecording(_ url: URL, in model: AppModel) {
    guard let format = RecordingFormat(url: url) else { return }
    model.recordingOpenTask?.cancel()
    model.diagnosticWorkspace.navigation.showingSnapshots = false
    model.section = .logs
    switch format {
    case .can:
        model.closePlayback()
        model.selectedCANCapture = url
    case .csv:
        model.selectedCANCapture = nil
        model.recordingOpenTask = Task { [weak model] in await model?.openLog(url) }
    }
}

@MainActor
func openLogPanel(_ model: AppModel) {
    if let url = chooseRecording(in: model.logsFolder) {
        openRecording(url, in: model)
    }
}

@MainActor
func chooseRecording(in directory: URL) -> URL? {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.commaSeparatedText, .plainText] +
        ["log", "candump", "can"].compactMap { UTType(filenameExtension: $0) }
    panel.directoryURL = directory
    panel.message = "Choose a CSV log or CAN recording"
    guard panel.runModal() == .OK else { return nil }
    return panel.url
}
