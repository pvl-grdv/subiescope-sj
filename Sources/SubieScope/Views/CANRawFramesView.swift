import Charts
import SSMKit
import SwiftUI

struct CANRawFramesView: View {
    let source: CANCaptureSource
    let entry: CANInventoryEntry
    let start: CANLogPosition
    let end: CANLogPosition

    let close: () -> Void
    @State private var history: [CANLogPosition] = []
    @State private var page: CANRawFramePage?
    @State private var byteIndex = 0
    @State private var error: String?

    private var position: CANLogPosition { history.last ?? start }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Raw Frames").font(.headline)
                    Text("\(entry.interface) · \(canFrameID(entry.messageID, extended: entry.isExtended)) · \(entry.actualDLC) bytes · \(entry.count) frames in this window")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Back to Frame Inventory", systemImage: "chevron.left", action: close)
                    .keyboardShortcut(.cancelAction)
            }
            if let page {
                bytePlot(page)
                Table(page.frames) {
                    TableColumn("Source Line") { frame in
                        Text(frame.sourceLine.formatted()).monospacedDigit()
                    }.width(min: 78, ideal: 100)
                    TableColumn("Recorded Timestamp") { frame in
                        Text(frame.timestampText).monospacedDigit().textSelection(.enabled)
                    }.width(min: 160, ideal: 220)
                    TableColumn("Payload") { frame in
                        Text(frame.payloadHex).monospaced().textSelection(.enabled)
                    }
                }
            } else if let error {
                ContentUnavailableView("Could Not Read Frames", systemImage: "exclamationmark.triangle",
                                       description: Text(error))
            } else {
                ProgressView("Reading raw frames…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Button("Previous Page", systemImage: "chevron.left") { history.removeLast() }
                    .disabled(history.isEmpty || (page == nil && error == nil))
                Text("Page \(history.count + 1)").font(.callout.monospacedDigit())
                Button("Next Page", systemImage: "chevron.right") {
                    if let next = page?.nextPosition { history.append(next) }
                }
                .disabled(page?.nextPosition == nil)
            }
        }
        .padding()
        .task(id: position) { await read(at: position) }
    }

    @ViewBuilder
    private func bytePlot(_ page: CANRawFramePage) -> some View {
        if entry.actualDLC == 0 {
            Text("These frames have an empty payload.").font(.callout).foregroundStyle(.secondary)
        } else if !page.frames.isEmpty {
            Picker("Payload Byte", selection: $byteIndex) {
                ForEach(0..<entry.actualDLC, id: \.self) { index in
                    Text("B\(index)").tag(index)
                }
            }
            .pickerStyle(.segmented)
            Chart(page.frames) { observation in
                if observation.frame.payload.indices.contains(byteIndex) {
                    PointMark(x: .value("Source Line", observation.sourceLine),
                              y: .value("Byte Value", Int(observation.frame.payload[byteIndex])))
                }
            }
            .chartXAxisLabel("Source line")
            .chartYAxisLabel("Byte value")
            .chartYScale(domain: 0...255)
            .frame(height: 145)
            .accessibilityLabel("Recorded byte B\(byteIndex) by source line")
        }
    }

    private func read(at position: CANLogPosition) async {
        page = nil
        error = nil
        let worker = Task.detached(priority: .userInitiated) { [source, entry, end] in
            try CANCaptureSource.withAccess(to: source.url) {
                try source.checkUnchanged()
                let raw = try CANLogImporter.readRawPage(from: source.url, entry: entry, startAt: position,
                                                         through: end, shouldCancel: { Task.isCancelled })
                try source.checkUnchanged()
                return raw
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
}
