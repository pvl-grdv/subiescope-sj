import SwiftUI

struct RecordingWindowView: View {
    @Environment(\.openWindow) private var openWindow
    var url: URL?
    let workspace: AppModel

    var body: some View {
        Group {
            if let url {
                switch RecordingFormat(url: url) {
                case .can:
                    CANCaptureView(initialURL: url).id(url)
                case .csv:
                    CSVRecordingWindow(url: url, workspace: workspace).id(url)
                case nil:
                    ContentUnavailableView("Unsupported recording", systemImage: "doc.badge.ellipsis")
                }
            } else {
                ContentUnavailableView("Open a recording", systemImage: "waveform.path")
            }
        }
        .navigationTitle(url?.lastPathComponent ?? "Recording")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Open Another Recording…", systemImage: "doc.badge.plus") {
                    if let url = chooseRecording(in: workspace.logsFolder) {
                        openWindow(id: "recording", value: url)
                    }
                }
                .help("Open a CSV log or CAN recording in another window")
            }
            .visibilityPriority(.high)
        }
    }
}

private struct CSVRecordingWindow: View {
    let url: URL
    let workspace: AppModel
    @State private var playback: LogPlayback?
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if let playback {
                LogViewerView(playback: playback)
            } else if let errorMessage {
                ContentUnavailableView("Could not open the log", systemImage: "exclamationmark.triangle",
                                       description: Text(errorMessage))
            } else {
                ProgressView("Reading recording…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            guard playback == nil else { return }
            do {
                playback = try await workspace.makeLogPlayback(url)
                if playback == nil { errorMessage = "\(url.lastPathComponent) contains no log rows." }
            } catch is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        .onDisappear { playback?.pause() }
    }
}
