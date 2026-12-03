import SSMKit
import SwiftUI

struct CANSessionEventsPane: View {
    let journal: URL
    let recording: CANRecording
    let seek: (Double) -> Void

    private let pageSize = 250
    @State private var pageNumber = 0
    @State private var page: CANSessionSummary.EventPage?
    @State private var selectedLine: Int?
    @State private var error: String?

    private var selectedEvent: CANSessionSummary.Event? {
        page?.events.first { $0.id == selectedLine }
    }

    private var seekTime: Double? {
        guard let adapterTime = selectedEvent?.adapterTimeMicroseconds,
              let start = recording.startTimestamp else { return nil }
        let offset = Double(adapterTime) / 1_000_000 - start
        return (0...recording.duration).contains(offset) ? offset : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let page {
                Table(page.events, selection: $selectedLine) {
                    TableColumn("Event", value: \.kind)
                    TableColumn("Host Elapsed") { event in
                        Text(event.elapsedHostMicroseconds.map { seconds($0) } ?? "—").monospacedDigit()
                    }.width(min: 96, ideal: 115)
                    TableColumn("CAN Timestamp") { event in
                        Text(event.adapterTimeMicroseconds.map {
                            (event.estimatedAdapterTime ? "≈ " : "") + seconds(Double($0))
                        } ?? "—").monospacedDigit()
                    }.width(min: 112, ideal: 150)
                    TableColumn("Details") { event in Text(details(event)).lineLimit(1) }
                }
                if let event = selectedEvent {
                    Text(details(event)).font(.caption.monospaced()).textSelection(.enabled)
                        .lineLimit(3)
                }
                if page.incompleteLastEvent {
                    Label("The journal ends with an incomplete event.", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                }
            } else if let error {
                ContentUnavailableView("Could Not Read Session Events", systemImage: "exclamationmark.triangle",
                                       description: Text(error))
            } else {
                ProgressView("Reading session events…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Button("Previous Page", systemImage: "chevron.left") { pageNumber -= 1 }
                    .disabled(pageNumber == 0 || page == nil)
                Text("Page \(pageNumber + 1)").font(.callout.monospacedDigit())
                Button("Next Page", systemImage: "chevron.right") { pageNumber += 1 }
                    .disabled(page?.hasNext != true)
                Spacer()
                Button("Move Playhead to Event", systemImage: "scope") {
                    if let seekTime { seek(seekTime) }
                }
                .disabled(seekTime == nil)
                .help("Move to the event when it falls within the open CAN window")
            }
        }
        .padding()
        .task(id: pageNumber) { await loadPage() }
    }

    private func loadPage() async {
        let offset = pageNumber * pageSize
        let limit = pageSize
        page = nil
        selectedLine = nil
        error = nil
        let worker = Task.detached(priority: .userInitiated) { [journal] in
            try CANCaptureSource.withAccess(to: journal) {
                try CANSessionSummary.eventPage(from: journal, offset: offset, limit: limit)
            }
        }
        do {
            let result = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: { worker.cancel() }
            if !Task.isCancelled { page = result }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func details(_ event: CANSessionSummary.Event) -> String {
        if let text = event.text { return text }
        let route = [event.txID, event.rxID].compactMap { $0 }.map { canFrameID($0) }.joined(separator: " → ")
        let payload = event.payload?.map { String(format: "%02X", $0) }.joined(separator: " ") ?? ""
        return [route, payload].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func seconds(_ microseconds: Double) -> String {
        String(format: "%.6f s", microseconds / 1_000_000)
    }
}
