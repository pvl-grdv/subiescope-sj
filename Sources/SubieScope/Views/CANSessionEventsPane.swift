import SSMKit
import SwiftUI

struct CANSessionEventsPane: View {
    let journal: URL
    let recording: CANRecording
    let seek: (Double) -> Void

    private let pageSize = 250
    private struct Query: Equatable {
        var number = 0
        var filter: CANSessionSummary.EventFilter = .all
    }

    @State private var query = Query()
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
            filters
            if let page {
                if let warning = page.recordingWarning {
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.callout).textSelection(.enabled)
                }
                eventTable(page)
                if let event = selectedEvent {
                    ScrollView {
                        Text(details(event, includeIdentity: true))
                            .font(.caption.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 90)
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
                Button("Previous Page", systemImage: "chevron.left") { query.number -= 1 }
                    .disabled(query.number == 0 || page == nil)
                Text("Page \(query.number + 1)").font(.callout.monospacedDigit())
                Button("Next Page", systemImage: "chevron.right") { query.number += 1 }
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
        .task(id: query) { await loadPage() }
    }

    private var filters: some View {
        HStack {
            Picker("Show", selection: Binding(
                get: { query.filter != .all },
                set: { query = Query(filter: $0 ? .moduleResults(family: nil) : .all) }
            )) {
                Text("All Events").tag(false)
                Text("Module Results").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(maxWidth: 260)

            if case .moduleResults(let family) = query.filter, let page {
                Picker("ECU", selection: Binding(
                    get: { family },
                    set: { query = Query(filter: .moduleResults(family: $0)) }
                )) {
                    Text("All Blocks").tag(String?.none)
                    ForEach(page.families, id: \.self) { id in Text(id).tag(Optional(id)) }
                }
                .fixedSize()
                ForEach(page.readStatusCounts.keys.sorted(), id: \.self) { status in
                    Text("\(page.readStatusCounts[status, default: 0]) \(status)")
                        .font(.callout.monospacedDigit())
                }
            }
        }
    }

    private func eventTable(_ page: CANSessionSummary.EventPage) -> some View {
        Table(page.events, selection: $selectedLine) {
            TableColumn("Event") { event in
                Text(event.readSetStatus ?? event.kind)
            }.width(min: 90, ideal: 110)
            if query.filter != .all {
                TableColumn("ECU") { event in Text(event.ecuFamily ?? "—") }.width(65)
                TableColumn("DID") { event in Text(event.diagnosticCode ?? "—").monospaced() }.width(60)
            }
            TableColumn("Host Elapsed") { event in
                Text(event.elapsedHostMicroseconds.map { seconds($0) } ?? "—").monospacedDigit()
            }.width(min: 96, ideal: 115)
            TableColumn("CAN Timestamp") { event in
                Text(event.adapterTimeMicroseconds.map {
                    (event.estimatedAdapterTime ? "≈ " : "") + seconds(Double($0))
                } ?? "—").monospacedDigit()
            }.width(min: 112, ideal: 150)
            TableColumn("Details") { event in
                Text(details(event, includeIdentity: query.filter == .all)).lineLimit(1)
            }
        }
        .overlay {
            if page.events.isEmpty && query.filter != .all {
                Text("No module results in this recording.").foregroundStyle(.secondary)
            }
        }
    }

    private func loadPage() async {
        let offset = query.number * pageSize
        let limit = pageSize
        let filter = query.filter
        page = nil
        selectedLine = nil
        error = nil
        let worker = Task.detached(priority: .userInitiated) { [journal] in
            try CANCaptureSource.withAccess(to: journal) {
                try CANSessionSummary.eventPage(from: journal, offset: offset, limit: limit, filter: filter)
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

    private func details(_ event: CANSessionSummary.Event, includeIdentity: Bool) -> String {
        var fields: [String?] = []
        if includeIdentity { fields += [event.ecuFamily, event.diagnosticCode] }
        fields += [event.readSetTitle, event.text, event.route, event.payloadHex]
        return fields.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func seconds(_ microseconds: Double) -> String {
        String(format: "%.6f s", microseconds / 1_000_000)
    }
}
