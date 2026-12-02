import Foundation
import Observation
import SSMKit

/// A recorded log opened for viewing and playback.
@MainActor
@Observable
final class LogPlayback {
    let url: URL
    let log: RecordedLog
    let isObservationRecording: Bool
    /// One parameter per log column, matched to the definitions by name where possible.
    let parameters: [ParameterDefinition]
    let conversions: [Conversion]
    /// Min/max of each column over the whole log.
    let extremes: [ClosedRange<Double>?]

    /// Current playback position in seconds.
    private(set) var playhead: Double = 0
    private(set) var playheadRow = 0
    /// Time under the mouse pointer, if it is over a chart.
    var hoverTime: Double?
    private(set) var isPlaying = false
    var speed: Double = 1
    private(set) var visibleRange: ClosedRange<Double>
    /// Columns shown as charts, in the order they were added. A column keeps its
    /// color slot for as long as it is charted.
    private(set) var chartColumns: [Int] = []
    private(set) var colorSlots: [Int: Int] = [:]

    @ObservationIgnored var onPlayhead: ((Double) -> Void)?
    @ObservationIgnored private var task: Task<Void, Never>?

    static let speeds: [Double] = [0.25, 0.5, 1, 2, 4, 8]

    init(url: URL, log: RecordedLog, definitions: [ParameterDefinition]) {
        self.url = url
        self.log = log
        let headers = log.columns.map(\.header)
        let legacyLayouts: [[PassiveCANChannel]] = [[.rpm, .speed], PassiveCANChannel.originalThermalLayout]
        let legacyPassive = legacyLayouts.contains { $0.map { $0.logColumn.header } == headers }
        isObservationRecording = log.observationRows || legacyPassive
        let broadcastHeaders = Dictionary(uniqueKeysWithValues: PassiveCANChannel.allCases.map {
            (legacyPassive ? $0.logColumn.header : $0.observationColumn.header, $0.parameter)
        })
        var parameters: [ParameterDefinition] = []
        var conversions: [Conversion] = []
        var used = Set<String>()
        for (i, column) in log.columns.enumerated() {
            let values = log.values[i].filter(\.isFinite)
            let integral = values.allSatisfy { $0 == $0.rounded() }
            let broadcast = isObservationRecording ? broadcastHeaders[column.header] : nil
            let match = broadcast ?? definitions.first { $0.name == column.name && !used.contains($0.id) }
            var conversion = match?.conversions.first { $0.units == column.units }
                ?? Conversion(units: column.units, expression: "x", format: integral ? "0" : "0.00")
            conversion.expression = "x"   // values in a log are already converted
            var parameter = match ?? ParameterDefinition(id: "LOG\(i)", name: column.name, kind: .standard,
                                                         conversions: [conversion])
            if used.contains(parameter.id) { parameter.id = "LOG\(i)" }
            used.insert(parameter.id)
            parameter.conversions = [conversion]
            parameters.append(parameter)
            conversions.append(conversion)
        }
        self.parameters = parameters
        self.conversions = conversions
        extremes = log.values.map { column in
            let finite = column.filter(\.isFinite)
            guard let lo = finite.min(), let hi = finite.max() else { return nil }
            return lo...hi
        }
        visibleRange = 0...max(log.duration, 0.001)
        if isObservationRecording {
            for i in parameters.indices where parameters[i].kind != .switchBit && extremes[i] != nil {
                toggleChart(i)
            }
            if chartColumns.isEmpty, let i = extremes.firstIndex(where: { $0 != nil }) { toggleChart(i) }
        } else {
            for column in Self.defaultCharts(log) { toggleChart(column) }
        }
    }

    var duration: Double { log.duration }
    var snapshotTime: Double { hoverTime ?? playhead }
    var snapshotRow: Int { hoverTime.map { log.row(at: $0) } ?? playheadRow }
    var isZoomed: Bool { visibleRange.lowerBound > 0.0001 || visibleRange.upperBound < duration - 0.0001 }

    func values(atRow row: Int) -> [String: Double] {
        guard log.time.indices.contains(row) else { return [:] }
        var out: [String: Double] = [:]
        for (i, p) in parameters.enumerated() { out[p.id] = log.values[i][row] }
        return out
    }

    // MARK: Transport

    func togglePlay() { isPlaying ? pause() : play() }

    func play() {
        guard duration > 0 else { return }
        if playhead >= duration { seek(0) }
        isPlaying = true
        task?.cancel()
        task = Task { [weak self] in
            var last = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard let self, self.isPlaying else { return }
                let now = Date()
                self.advance(by: now.timeIntervalSince(last))
                last = now
            }
        }
    }

    func pause() {
        isPlaying = false
        task?.cancel()
        task = nil
    }

    private func advance(by dt: Double) {
        let t = playhead + dt * speed
        if t >= duration {
            seek(duration)
            pause()
        } else {
            seek(t)
        }
    }

    /// Moves the playhead; the visible window follows when the playhead leaves it.
    func seek(_ t: Double) {
        let time = min(max(0, t), duration)
        movePlayhead(to: time, row: time == 0 ? 0 : log.row(at: time))
    }

    private func movePlayhead(to time: Double, row: Int) {
        playhead = time
        playheadRow = row
        if !visibleRange.contains(playhead) {
            let width = visibleRange.upperBound - visibleRange.lowerBound
            let start = min(max(0, playhead - width * 0.1), max(0, duration - width))
            visibleRange = start...(start + width)
        }
        onPlayhead?(playhead)
    }

    func step(rows: Int) {
        guard log.rowCount > 0 else { return }
        let row = min(max(0, playheadRow + rows), log.rowCount - 1)
        movePlayhead(to: log.time[row], row: row)
    }

    // MARK: Zoom

    func zoom(to range: ClosedRange<Double>) {
        let lo = max(0, range.lowerBound), hi = min(duration, range.upperBound)
        guard hi - lo >= 0.25 else { return }
        visibleRange = lo...hi
    }

    /// Zooms by `factor` (<1 zooms in) keeping `anchor` in place.
    func zoom(by factor: Double, around anchor: Double) {
        guard duration > 0 else { return }
        let width = visibleRange.upperBound - visibleRange.lowerBound
        let newWidth = min(duration, max(0.5, width * factor))
        let ratio = width > 0 ? (anchor - visibleRange.lowerBound) / width : 0.5
        var lo = anchor - newWidth * ratio
        lo = min(max(0, lo), max(0, duration - newWidth))
        visibleRange = lo...(lo + newWidth)
    }

    func resetZoom() {
        visibleRange = 0...max(duration, 0.001)
    }

    // MARK: Charts

    func toggleChart(_ column: Int) {
        if let i = chartColumns.firstIndex(of: column) {
            chartColumns.remove(at: i)
            colorSlots[column] = nil
        } else {
            chartColumns.append(column)
            let taken = Set(colorSlots.values)
            colorSlots[column] = (0..<SeriesPalette.count).first { !taken.contains($0) } ?? (colorSlots.count % SeriesPalette.count)
        }
    }

    func moveChart(_ column: Int, up: Bool) {
        guard let i = chartColumns.firstIndex(of: column) else { return }
        let j = up ? i - 1 : i + 1
        guard chartColumns.indices.contains(j) else { return }
        chartColumns.swapAt(i, j)
    }

    static func defaultCharts(_ log: RecordedLog) -> [Int] {
        let wanted = ["engine speed", "manifold relative", "feedback knock", "fine learning knock", "a/f sensor #1", "iam"]
        let available = log.columns.indices.filter { log.values[$0].contains(where: \.isFinite) }
        var picks: [Int] = []
        for name in wanted {
            if let column = available.first(where: { log.columns[$0].name.lowercased().hasPrefix(name) }),
               !picks.contains(column) {
                picks.append(column)
            }
        }
        if picks.isEmpty { picks = Array(available.prefix(4)) }
        return picks
    }
}

/// Formats seconds as m:ss.s
func formatLogTime(_ t: Double, decimals: Int = 1) -> String {
    guard t.isFinite else { return "–" }
    // Rounded first, so 59.96 s becomes 1:00.0 and not 0:60.0.
    let scale = pow(10, Double(decimals))
    let rounded = (t * scale).rounded() / scale
    let minutes = Int(rounded) / 60
    let seconds = rounded - Double(minutes * 60)
    // Two digits of seconds, plus the point and the decimals when there are any.
    let width = decimals == 0 ? 2 : decimals + 3
    return String(format: "%d:%0\(width).\(decimals)f", minutes, seconds)
}
