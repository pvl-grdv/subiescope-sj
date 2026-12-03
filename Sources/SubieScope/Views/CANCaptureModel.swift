import Foundation
import Observation
import SSMKit
import SwiftUI
import UniformTypeIdentifiers

/// An offline document session. It never owns or opens a vehicle transport.
@MainActor
@Observable
final class CANCaptureModel {
    private(set) var recording: CANRecording?
    private(set) var source: CANCaptureSource?
    private var previousWindows: [CANLogPosition] = []
    private(set) var isImporting = false
    private(set) var isPreparingChart = false
    private(set) var isPreparingExport = false
    private(set) var error: String?
    private(set) var status: String?
    private(set) var chartPoints: [CANPlotObservation] = []
    var search = ""
    var playhead: Double = 0
    var playbackSpeed: Double = 1
    private(set) var isPlaying = false
    var gaugeSeriesIDs: Set<String> = []
    var selectedSeriesID: String? {
        didSet { if selectedSeriesID != oldValue { prepareChart() } }
    }

    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var chartGeneration: UInt64 = 0
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored private var chartTask: Task<Void, Never>?
    @ObservationIgnored private var exportWorker: Task<Data, Error>?
    @ObservationIgnored private var playbackTask: Task<Void, Never>?

    var selectedSeries: CANSignalSeries? {
        recording?.series.first { $0.id == selectedSeriesID }
    }

    var filteredSeries: [CANSignalSeries] {
        guard let recording else { return [] }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return recording.series }
        return recording.series.filter {
            [$0.signal.name, $0.messageName, $0.interface, canFrameID($0.messageID)]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var exportFilename: String {
        let source = recording.map { ($0.sourceName as NSString).deletingPathExtension } ?? "can"
        let partial = isWindowed ? "-window-\(windowNumber)" : ""
        let signal = selectedSeries?.signal.name.replacingOccurrences(of: "/", with: "-") ?? "signal"
        return "\(source)\(partial)-\(signal)-observations.csv"
    }

    var canOpenPreviousWindow: Bool { !previousWindows.isEmpty }
    var windowNumber: Int { previousWindows.count + 1 }
    var isWindowed: Bool { canOpenPreviousWindow || recording?.isTruncated == true }

    func open(_ url: URL) {
        load(url, startAt: .beginning, history: [], existingSource: nil)
    }

    func openNextWindow() {
        guard let source, let recording, let next = recording.nextPosition else { return }
        load(source.url, startAt: next, history: previousWindows + [recording.startPosition], existingSource: source)
    }

    func openPreviousWindow() {
        guard let source, let previous = previousWindows.last else { return }
        load(source.url, startAt: previous, history: Array(previousWindows.dropLast()), existingSource: source)
    }

    private func load(_ url: URL, startAt start: CANLogPosition, history: [CANLogPosition],
                      existingSource: CANCaptureSource?) {
        cancelTasks()
        let requestGeneration = generation
        if existingSource == nil {
            recording = nil
            source = nil
            previousWindows = []
            selectedSeriesID = nil
            gaugeSeriesIDs = []
            chartPoints = []
            search = ""
            playhead = 0
        }
        error = nil
        status = nil
        isImporting = true
        importTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                try CANCaptureSource.withAccess(to: url) {
                    let source = try existingSource ?? CANCaptureSource(url: url)
                    try source.checkUnchanged()
                    let profile = try CANProfile.foresterSJ()
                    let capture = try CANLogImporter.read(from: url, profile: profile, startAt: start,
                                                          shouldCancel: { Task.isCancelled })
                    try source.checkUnchanged()
                    return (source, capture)
                }
            }
            do {
                let (source, capture) = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: { worker.cancel() }
                guard let self, !Task.isCancelled, self.generation == requestGeneration else { return }
                self.recording = capture
                self.source = source
                self.previousWindows = history
                self.playhead = 0
                if existingSource == nil {
                    self.gaugeSeriesIDs = Self.initialGauges(in: capture)
                }
                self.isImporting = false
                self.importTask = nil
                if let selected = self.selectedSeriesID, capture.series.contains(where: { $0.id == selected }) {
                    self.prepareChart()
                } else {
                    self.selectedSeriesID = capture.series.first(where: { $0.signal.name == "Engine_RPM" })?.id
                        ?? capture.series.first?.id
                }
                if capture.statistics.framesRead == 0 {
                    self.status = "No supported CAN frames were found. Check the capture format in Frames & Quality."
                }
            } catch {
                guard let self, !Task.isCancelled, self.generation == requestGeneration else { return }
                self.isImporting = false
                self.importTask = nil
                self.error = error.localizedDescription
            }
        }
    }

    func cancelImport() {
        cancelTasks()
        status = "Import cancelled."
    }

    func cancelTasks() {
        pausePlayback()
        generation &+= 1
        chartGeneration &+= 1
        importTask?.cancel()
        chartTask?.cancel()
        exportWorker?.cancel()
        importTask = nil
        chartTask = nil
        exportWorker = nil
        isImporting = false
        isPreparingChart = false
        isPreparingExport = false
    }

    func stepToObservation(forward: Bool) {
        guard let time = selectedSeries?.adjacentObservationTime(to: playhead, forward: forward) else { return }
        pausePlayback()
        playhead = time
    }

    func togglePlayback() {
        if isPlaying {
            pausePlayback()
            return
        }
        guard let recording, recording.duration > 0 else { return }
        let end = recording.duration
        if playhead >= end { playhead = 0 }
        isPlaying = true
        playbackTask = Task { [weak self] in
            let clock = ContinuousClock()
            var last = clock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(33)) }
                catch { return }
                guard let self, !Task.isCancelled else { return }
                let now = clock.now
                let elapsed = (now - last).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                self.playhead = min(end, self.playhead + seconds * self.playbackSpeed)
                if self.playhead >= end {
                    self.pausePlayback()
                    return
                }
                last = now
            }
        }
    }

    private func pausePlayback() {
        playbackTask?.cancel()
        playbackTask = nil
        isPlaying = false
    }

    private static func initialGauges(in recording: CANRecording) -> Set<String> {
        let qualified = recording.series.compactMap { series -> (series: CANSignalSeries, channel: PassiveCANChannel)? in
            guard let channel = PassiveCANChannel.recordedChannel(for: series), !channel.isSwitch else { return nil }
            return (series, channel)
        }
        guard let bus = (qualified.first { $0.channel == .rpm } ?? qualified.first)?.series.interface else {
            return Set(recording.series.prefix(1).map(\.id))
        }
        return Set(qualified.filter { $0.series.interface == bus }.map { $0.series.id })
    }

    func report(_ error: Error) {
        if (error as? CocoaError)?.code == .userCancelled { return }
        self.error = error.localizedDescription
    }

    private func prepareChart() {
        chartGeneration &+= 1
        let requestGeneration = chartGeneration
        chartTask?.cancel()
        chartPoints = []
        guard let series = selectedSeries else { isPreparingChart = false; return }
        isPreparingChart = true
        chartTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                Self.plotPreview(series.points, maximum: 2_000,
                                 signalName: series.signal.name, unit: series.signal.unit)
            }
            let points = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard let self, !Task.isCancelled, self.chartGeneration == requestGeneration else { return }
            self.chartPoints = points
            self.isPreparingChart = false
            self.chartTask = nil
        }
    }

    /// Export the retained observations of one signal, never display sampling or held values.
    func prepareSelectedCSV() async -> (document: CANObservationsDocument, filename: String)? {
        guard let recording, let series = selectedSeries, !isPreparingExport else { return nil }
        let requestGeneration = generation
        let filename = exportFilename
        let context = CANExportContext(recording: recording)
        isPreparingExport = true
        error = nil
        let worker = Task.detached(priority: .userInitiated) {
            try Self.csv(series: series, context: context)
        }
        exportWorker = worker
        defer {
            if generation == requestGeneration {
                isPreparingExport = false
                exportWorker = nil
            }
        }
        do {
            let data = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: { worker.cancel() }
            guard generation == requestGeneration, !Task.isCancelled else { return nil }
            return (CANObservationsDocument(data: data), filename)
        } catch {
            if generation == requestGeneration, !Task.isCancelled { self.error = error.localizedDescription }
            return nil
        }
    }

    /// Keep the first and last observations and each bucket's actual extrema with their original times.
    /// This is only a bounded chart preview; snapshots and export use the complete retained series.
    nonisolated private static func plotPreview(
        _ points: [CANObservation], maximum: Int, signalName: String, unit: String?
    ) -> [CANPlotObservation] {
        func item(_ index: Int) -> CANPlotObservation {
            let point = points[index]
            return CANPlotObservation(
                time: point.time, value: point.value,
                accessibilityLabel: "\(signalName) at \(canTime(point.time))",
                accessibilityValue: "\(canValue(point.value)) \(unit ?? "")"
            )
        }
        guard points.count > maximum else { return points.indices.map(item) }
        let buckets = max(1, (maximum - 2) / 2)
        var result = [item(0)]
        result.reserveCapacity(maximum)
        for bucket in 0..<buckets {
            if Task.isCancelled { return [] }
            let start = 1 + (points.count - 2) * bucket / buckets
            let end = 1 + (points.count - 2) * (bucket + 1) / buckets
            var low = start, high = start
            for index in start..<end {
                if points[index].value < points[low].value { low = index }
                if points[index].value > points[high].value { high = index }
            }
            result.append(item(min(low, high)))
            if low != high { result.append(item(max(low, high))) }
        }
        result.append(item(points.count - 1))
        return result
    }

    nonisolated private static func csv(series: CANSignalSeries, context: CANExportContext) throws -> Data {
        func escaped(_ field: String) -> String { "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        var output = "elapsed_seconds,timestamp_seconds,source_line,bus,frame_id,id_width_bits,message,signal,series_id,value,raw_bits,raw_value,unit,enum_label,outside_declared_range,profile_id,profile_revision,verification,capture_source,capture_is_truncated,capture_truncation_reasons,retained_duration_seconds,retained_frame_count,total_retained_observations,window_first_line,window_last_line\n"
        for (index, point) in series.points.enumerated() {
            if index % 1_024 == 0 { try Task.checkCancellation() }
            let fields: [String] = [String(point.time), point.timestampText, String(point.sourceLine), series.interface,
                          canFrameID(series.messageID), series.isExtended ? "29" : "11",
                          series.messageName, series.signal.name, series.id,
                          String(point.value), String(point.rawBits), String(point.rawValue), series.signal.unit ?? "",
                          point.enumLabel ?? "", String(point.isOutsideDeclaredRange), context.profileID,
                          context.revisions, context.verification, context.sourceName, String(context.isTruncated),
                          context.truncationReasons, String(context.duration), String(context.retainedFrames),
                          String(context.retainedObservations), String(context.firstLine), String(context.lastLine)]
            output += fields.map(escaped).joined(separator: ",") + "\n"
        }
        return Data(output.utf8)
    }
}

/// Bounded scalar metadata copied with the selected series before the export worker starts.
/// Only the filename is retained; a user's private directory path never enters the CSV.
private struct CANExportContext: Sendable {
    let sourceName: String
    let isTruncated: Bool
    let truncationReasons: String
    let duration: Double
    let retainedFrames: Int
    let retainedObservations: Int
    let firstLine: Int
    let lastLine: Int
    let profileID: String
    let revisions: String
    let verification: String

    init(recording: CANRecording) {
        sourceName = recording.sourceName
        isTruncated = recording.isTruncated || recording.startPosition != .beginning
        truncationReasons = recording.truncationReasons.map(\.rawValue).sorted().joined(separator: ";")
        duration = recording.duration
        retainedFrames = recording.statistics.framesRead
        retainedObservations = recording.statistics.observations
        firstLine = recording.startPosition.precedingLines + 1
        lastLine = recording.endPosition.precedingLines
        profileID = recording.profile.id
        revisions = Set(recording.profile.provenance.map(\.revision)).sorted().joined(separator: ";")
        verification = recording.profile.verification
    }
}

struct CANCaptureSource: Sendable {
    let url: URL
    private let byteCount: Int?
    private let modifiedAt: Date?

    init(url: URL) throws {
        let attributes = try Self.attributes(at: url)
        self.url = url
        byteCount = attributes.fileSize
        modifiedAt = attributes.contentModificationDate
    }

    func checkUnchanged() throws {
        let attributes = try Self.attributes(at: url)
        guard attributes.fileSize == byteCount, attributes.contentModificationDate == modifiedAt else {
            throw CANImportError.invalidPosition
        }
    }

    private static func attributes(at url: URL) throws -> URLResourceValues {
        // Resolve a fresh URL so resource values from an earlier read are not reused.
        let file = URL(fileURLWithPath: url.path).resolvingSymlinksInPath()
        return try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
    }

    static func withAccess<T>(to url: URL, _ use: () throws -> T) rethrows -> T {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try use()
    }
}

struct CANPlotObservation: Sendable {
    let time: Double
    let value: Double
    let accessibilityLabel: String
    let accessibilityValue: String
}

struct CANObservationsDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText] }
    var data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

func canFrameID(_ id: UInt32, extended: Bool = false) -> String {
    String(format: extended ? "0x%08X" : "0x%03X", id)
}

func canTime(_ seconds: Double) -> String { String(format: "%.3f s", seconds) }

func canValue(_ value: Double) -> String {
    value.formatted(.number.precision(.fractionLength(0...4)))
}
