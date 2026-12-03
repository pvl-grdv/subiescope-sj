import Charts
import SSMKit
import SwiftUI
import UniformTypeIdentifiers

/// CAN recordings have their own viewer so broadcast fields never acquire SSM/OBD identities.
struct CANCaptureView: View {
    private let initialURL: URL?
    @Environment(\.dismiss) private var dismiss
    @State private var model = CANCaptureModel()
    @State private var importing = false
    @State private var exporting = false
    @State private var exportDocument = CANObservationsDocument(data: Data())
    @State private var exportName = "can-observations.csv"

    init(initialURL: URL? = nil) { self.initialURL = initialURL }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let error = model.error {
                CANNotice(title: "Could not complete the operation", detail: error, symbol: "exclamationmark.triangle")
            }
            if let status = model.status {
                CANNotice(title: status, detail: nil, symbol: "info.circle")
            }
            if model.isPreparingExport {
                ProgressView("Preparing all retained observations for CSV…")
                    .controlSize(.small)
                    .padding(.bottom, 8)
            }
            content
        }
        .frame(minWidth: 900, idealWidth: 1_100, minHeight: 620, idealHeight: 760)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText, .data]) { result in
            switch result {
            case .success(let url): model.open(url)
            case .failure(let error): model.report(error)
            }
        }
        .fileExporter(isPresented: $exporting, document: exportDocument,
                      contentType: .commaSeparatedText, defaultFilename: exportName) { result in
            if case .failure(let error) = result { model.report(error) }
        }
        .task {
            if let initialURL, model.recording == nil, !model.isImporting { model.open(initialURL) }
        }
        .onDisappear { model.cancelTasks() }
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("CAN Capture").font(.title2.weight(.semibold))
                Text(model.recording?.sourceName ?? "Open a recorded Forester SJ CAN log")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button("Import CAN Capture…", systemImage: "square.and.arrow.down") { importing = true }
                .disabled(model.isImporting)
            Button("Export Signal CSV…", systemImage: "square.and.arrow.up") {
                Task {
                    if let result = await model.prepareSelectedCSV() {
                        exportDocument = result.document
                        exportName = result.filename
                        exporting = true
                    }
                }
            }
            .disabled(model.selectedSeries == nil || model.isPreparingExport || model.isImporting)
            .help("Export every retained observation of the selected signal, including its original timestamp")
            Button("Done") { model.cancelTasks(); dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding()
    }

    @ViewBuilder
    private var content: some View {
        if model.isImporting {
            VStack(spacing: 14) {
                ProgressView("Reading CAN capture…")
                Button("Cancel Import") { model.cancelImport() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let recording = model.recording {
            CANRecordingSummary(recording: recording)
            if model.isWindowed {
                HStack(spacing: 12) {
                    Button("Previous Window", systemImage: "chevron.left") { model.openPreviousWindow() }
                        .disabled(!model.canOpenPreviousWindow || model.isPreparingExport)
                    Text("Window \(model.windowNumber) · Lines \(recording.startPosition.precedingLines + 1)–\(recording.endPosition.precedingLines)")
                        .font(.callout.monospacedDigit())
                    Button("Next Window", systemImage: "chevron.right") { model.openNextWindow() }
                        .disabled(recording.nextPosition == nil || model.isPreparingExport)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.bottom, 8)
                if recording.isTruncated && recording.nextPosition == nil {
                    CANNotice(title: "Could not continue reading this capture",
                              detail: recording.truncationReasons.map(\.displayName).joined(separator: ", "),
                              symbol: "exclamationmark.triangle")
                }
            }
            CANCapturePlaybackBar(model: model, duration: recording.duration)
                .padding(.horizontal)
                .padding(.bottom, 8)
            TabView {
                CANSignalsPane(model: model, recording: recording)
                    .tabItem { Label("Signals", systemImage: "waveform.path") }
                CANGaugesPane(model: model, series: recording.series)
                    .tabItem { Label("Gauges", systemImage: "gauge.with.dots.needle.33percent") }
                CANInventoryPane(recording: recording, source: model.source)
                    .tabItem { Label("Frames & Quality", systemImage: "list.bullet.rectangle") }
                if let source = model.source, let journal = CANSessionSummary.companionJournal(for: source.url) {
                    CANSessionEventsPane(journal: journal, recording: recording) { model.playhead = $0 }
                        .id(journal)
                        .tabItem { Label("Session Events", systemImage: "list.bullet.rectangle.portrait") }
                }
                CANProfilePane(profile: recording.profile)
                    .tabItem { Label("Profile & Sources", systemImage: "doc.text.magnifyingglass") }
            }
            .padding(.horizontal)
            .padding(.bottom)
        } else {
            ContentUnavailableView {
                Label("Open a CAN capture", systemImage: "waveform.path")
            } description: {
                Text("Open a Forester SJ candump log to inspect signals and original frame bytes. Thermal and transmission definitions are specific to the North American 2017 FB25/CVT.")
            } actions: {
                Button("Choose Capture…") { importing = true }.buttonStyle(.borderedProminent)
                Text("Offline viewer · No adapter connection is required")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct CANRecordingSummary: View {
    let recording: CANRecording

    var body: some View {
        HStack(spacing: 24) {
            metric("Frames", recording.statistics.framesRead.formatted())
            metric("Decoded frames", recording.statistics.decodedFrames.formatted())
            metric("Signals", recording.series.count.formatted())
            metric("Observations", recording.statistics.observations.formatted())
            metric("Duration", canTime(recording.duration))
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                Text(recording.profile.name).font(.callout)
                Text("Selected decoding profile").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 12)
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }
}

private struct CANSignalsPane: View {
    @Bindable var model: CANCaptureModel
    let recording: CANRecording

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                TextField("Search signals, frames or bus", text: $model.search)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search CAN signals")
                    .padding(10)
                List(selection: $model.selectedSeriesID) {
                    ForEach(model.filteredSeries) { series in
                        CANSignalRow(series: series).tag(series.id)
                    }
                }
                .overlay {
                    if model.filteredSeries.isEmpty {
                        ContentUnavailableView("No matching signals", systemImage: "magnifyingglass",
                                               description: Text("Review Frames & Quality for unknown IDs or length mismatches."))
                    }
                }
            }
            .frame(minWidth: 230, idealWidth: 280, maxWidth: 360)
            if let series = model.selectedSeries {
                CANSignalDetail(series: series, duration: recording.duration,
                                points: model.chartPoints, isPreparingChart: model.isPreparingChart,
                                playhead: $model.playhead)
                    .frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("Select a signal", systemImage: "chart.xyaxis.line",
                                       description: Text("Each signal keeps its own observation times."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

private struct CANSignalRow: View {
    let series: CANSignalSeries

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(series.signal.name).lineLimit(1)
            Text("\(series.interface) · \(canFrameID(series.messageID)) · \(series.signal.unit ?? "unit unspecified")")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Text("\(series.points.count.formatted()) observations")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

private struct CANSignalDetail: View {
    let series: CANSignalSeries
    let duration: Double
    let points: [CANPlotObservation]
    let isPreparingChart: Bool
    @Binding var playhead: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(series.signal.name).font(.title3.weight(.semibold))
                Text("\(series.interface) · \(canFrameID(series.messageID)) · \(series.isExtended ? "29-bit" : "11-bit") · \(series.messageName)")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            CANSignalSnapshotView(series: series, time: playhead)
            Group {
                if isPreparingChart {
                    ProgressView("Preparing chart…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    CANObservationChart(points: points, signalName: series.signal.name,
                                        unit: series.signal.unit, duration: duration, playhead: $playhead)
                        .id(series.id)
                }
            }
            .frame(minHeight: 180)
            Text(chartExplanation).font(.caption).foregroundStyle(.secondary)
        }
        .padding()
    }

    private var chartExplanation: String {
        if points.count < series.points.count {
            return "Chart preview: \(points.count.formatted()) of \(series.points.count.formatted()) real observations (bucket minima/maxima and endpoints). Snapshot and CSV retain every imported observation."
        }
        return "Points are actual observations. Gaps are left unfilled; the snapshot shows the last observation at or before the selected time."
    }
}

private struct CANSignalSnapshotView: View {
    let series: CANSignalSeries
    let time: Double

    var body: some View {
        GroupBox {
            if let snapshot = series.snapshot(at: time) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(snapshot.observation.enumLabel ?? canValue(snapshot.observation.value))
                            .font(.system(size: 27, weight: .medium, design: .rounded)).monospacedDigit()
                        Text(series.signal.unit ?? "Unit unspecified in source")
                            .font(.caption).foregroundStyle(.secondary)
                        if snapshot.observation.isOutsideDeclaredRange {
                            Label("Outside the source's declared range", systemImage: "exclamationmark.triangle")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 4) {
                        Text("Observed at \(canTime(snapshot.observation.time))")
                        Text("Age: \(canTime(snapshot.age))")
                        Text("Raw: \(canValue(snapshot.observation.rawValue))")
                        Text("Source line \(snapshot.observation.sourceLine)")
                    }
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("No observation at or before \(canTime(time))")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct CANObservationChart: View {
    let points: [CANPlotObservation]
    let signalName: String
    let unit: String?
    let duration: Double
    @Binding var playhead: Double
    @State private var selectedTime: Double?

    var body: some View {
        Chart {
            ForEach(points) { point in
                PointMark(x: .value("Time (s)", point.time), y: .value(signalName, point.value))
                    .symbolSize(10)
                    .accessibilityLabel("\(signalName) at \(point.timeLabel)")
                    .accessibilityValue("\(point.valueLabel) \(unit ?? "")")
            }
            RuleMark(x: .value("Snapshot time", playhead))
                .foregroundStyle(.secondary)
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                .accessibilityHidden(true)
        }
        .chartXScale(domain: 0...max(duration, 0.001))
        .chartXAxisLabel("Time since start (s)")
        .chartYAxisLabel(unit ?? "Source unit unspecified")
        .chartXSelection(value: $selectedTime)
        .onChange(of: selectedTime) { _, value in
            if let value { playhead = min(max(0, value), duration) }
        }
        .accessibilityLabel("\(signalName), recorded CAN observations")
    }
}

private struct CANInventoryPane: View {
    let recording: CANRecording
    let source: CANCaptureSource?
    @State private var selectedID: String?
    @State private var rawEntry: CANInventoryEntry?

    private var selectedEntry: CANInventoryEntry? {
        recording.inventory.first { $0.id == selectedID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            CANQualitySummary(statistics: recording.statistics)
            Table(recording.inventory, selection: $selectedID) {
                TableColumn("Bus", value: \.interface).width(min: 60, ideal: 85)
                TableColumn("CAN ID") { entry in
                    Text(canFrameID(entry.messageID, extended: entry.isExtended)).monospaced()
                }.width(min: 70, ideal: 90)
                TableColumn("Format") { entry in Text(entry.isExtended ? "29-bit" : "11-bit") }
                    .width(55)
                TableColumn("Message") { entry in Text(entry.messageName ?? "Unknown ID") }
                    .width(min: 110, ideal: 190)
                TableColumn("Bytes") { entry in
                    if let expected = entry.expectedDLC, let short = entry.shortDLC {
                        Text("\(entry.actualDLC) / \(short) or \(expected)")
                    } else {
                        Text(entry.expectedDLC.map { "\(entry.actualDLC) / \($0) expected" } ?? "\(entry.actualDLC)")
                    }
                }.width(min: 100, ideal: 125)
                TableColumn("Frames") { entry in Text(entry.count.formatted()).monospacedDigit() }
                    .width(min: 65, ideal: 85)
                TableColumn("Layout") { entry in
                    Text(layoutStatus(entry))
                }.width(min: 100, ideal: 140)
            }
            GroupBox("Original payload examples") {
                if let entry = selectedEntry {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("\(entry.interface) · \(canFrameID(entry.messageID, extended: entry.isExtended)) · \(entry.actualDLC) bytes")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("Browse Raw Frames…") { rawEntry = entry }
                                .disabled(source == nil)
                        }
                        ForEach(entry.examplePayloads, id: \.self) { payload in
                            Text(payload).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("Select a frame row to browse its recorded payloads.")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Text("Raw frames include unknown IDs and length mismatches. The decoder displays checksum and counter fields as data without verifying integrity.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Plain candump logs do not establish capture direction or transport loss. Counts describe the current window.")
                .font(.caption).foregroundStyle(.secondary)
            if recording.statistics.timestampReversals > 0 {
                Text("Playback is ordered by timestamp. Original source line numbers remain attached to observations and are included in CSV exports.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding()
        .sheet(item: $rawEntry) { entry in
            if let source {
                CANRawFramesView(source: source, entry: entry,
                                 start: recording.startPosition, end: recording.endPosition)
            }
        }
    }

    private func layoutStatus(_ entry: CANInventoryEntry) -> String {
        guard let expected = entry.expectedDLC else { return "Unknown" }
        if entry.actualDLC == entry.shortDLC { return "Short layout" }
        if expected != entry.actualDLC { return "DLC mismatch" }
        let message = recording.profile.messages.first { $0.id == entry.messageID && $0.isExtended == entry.isExtended }
        return message?.signals.isEmpty == true ? "No defined signals" : "Matches profile"
    }
}

private struct CANQualitySummary: View {
    let statistics: CANImportStatistics

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 26, verticalSpacing: 8) {
            GridRow {
                item("Unknown ID frames", statistics.unknownIDFrames)
                item("DLC mismatches", statistics.dlcMismatchFrames)
                item("Malformed lines", statistics.malformedLines)
            }
            GridRow {
                item("Unsupported frames", statistics.unsupportedFrames)
                item("Timestamp reversals", statistics.timestampReversals)
                item("Values outside declared range", statistics.outOfRangeObservations)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func item(_ title: String, _ count: Int) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Text(count.formatted()).monospacedDigit()
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}

private struct CANProfilePane: View {
    let profile: CANProfile

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(profile.name).font(.title3.weight(.semibold))
                LabeledContent("Platform", value: profile.platform)
                LabeledContent("Source model years", value: profile.modelYears.map { String($0) }.joined(separator: ", "))
                LabeledContent("Definition status", value: profile.verification)
                Text("Check the selected platform and model year against the vehicle that produced the recording. Field definitions and their sources are listed below.")
                    .foregroundStyle(.secondary)
                Divider()
                ForEach(profile.provenance, id: \.sourceURL) { source in
                    VStack(alignment: .leading, spacing: 7) {
                        Text(source.attribution).font(.headline)
                        if let url = URL(string: source.sourceURL), url.scheme == "https" {
                            Link(source.sourceURL, destination: url).textSelection(.enabled)
                        } else {
                            Text(source.sourceURL).textSelection(.enabled)
                        }
                        LabeledContent("Revision", value: source.revision)
                        LabeledContent("License", value: source.license)
                        LabeledContent("Git blob", value: source.gitBlobSHA)
                    }
                    .font(.callout)
                    .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
    }
}

private struct CANNotice: View {
    let title: String
    let detail: String?
    let symbol: String

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: symbol).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout.weight(.medium))
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
        }
        .padding(10)
        .background(.quaternary)
        .accessibilityElement(children: .combine)
    }
}

private extension CANImportLimit {
    var displayName: String {
        switch self {
        case .frameLimit: return "250,000-frame limit"
        case .inputByteLimit: return "64 MiB input limit"
        case .observationLimit: return "500,000-observation limit"
        case .seriesLimit: return "512-series limit"
        case .inventoryLimit: return "1,024-entry frame inventory limit"
        }
    }
}
