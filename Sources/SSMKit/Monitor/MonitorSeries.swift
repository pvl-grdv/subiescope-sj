import Foundation

public struct MonitorChannel: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let unit: String
    public let group: String

    public init(id: String, name: String, unit: String, group: String) {
        self.id = id
        self.name = name
        self.unit = unit
        self.group = group
    }

    /// A numerical reading can have two sources, a saved factory list or a reviewed DTM reply.
    /// Never match by a translated name alone, or assume equal semantics for unrelated state codes.
    public static func factoryKey(family: String, number: String, name: String, unit: String) -> String {
        key("factory", family, number, name, unit)
    }

    /// Length prefixes keep source, signal, unit and occurrence unambiguous even in imported headings.
    public static func key(_ parts: String...) -> String {
        parts.map { "\($0.utf8.count):\($0)" }.joined()
    }
}

public struct MonitorPoint: Sendable, Equatable, Encodable {
    public let time: Double
    public let value: Double
    public let line: Int

    public init(time: Double, value: Double, line: Int = 0) {
        self.time = time
        self.value = value
        self.line = line
    }
}

public struct MonitorSeries: Identifiable, Sendable {
    public struct Statistics: Sendable, Encodable {
        public let samples: Int
        public let missing: Int
        public let minimum: Double?
        public let maximum: Double?
        public let hertz: Double?
        public let maxInterval: Double?
        public let medianInterval: Double?
        public let gaps: Int
    }

    public var id: String { channel.id }
    public let channel: MonitorChannel
    public let labels: [Int: String]
    public let points: [MonitorPoint]
    /// Each index starts a new polyline. Never interpolate across an unavailable measurement.
    public let breaks: [Int]
    public let stats: Statistics

    public init(channel: MonitorChannel, points input: [MonitorPoint], labels: [Int: String] = [:]) {
        self.channel = channel
        self.labels = labels
        let ordered = zip(input, input.dropFirst()).contains { $0.time > $1.time }
            ? input.sorted { $0.time < $1.time } : input
        var kept: [MonitorPoint] = []
        kept.reserveCapacity(input.count)
        var low = Double.infinity, high = -Double.infinity
        var split: [Int] = []
        var invalid = false
        var intervals: [Double] = []
        for p in ordered {
            guard p.time.isFinite, p.value.isFinite else { invalid = true; continue }
            if let last = kept.last {
                if invalid { split.append(kept.count) }
                if p.time > last.time { intervals.append(p.time - last.time) }
            }
            invalid = false
            kept.append(p)
            low = min(low, p.value)
            high = max(high, p.value)
        }
        let largest = intervals.max()
        // A gap is a visualization aid, not proof of dropped frames or a transport timeout.
        intervals.sort()
        let middle = intervals.count / 2
        let median: Double? = intervals.isEmpty ? nil : (intervals[middle] + intervals[(intervals.count - 1) / 2]) / 2
        if intervals.count >= 3, let median {
            let threshold = max(0.25, 4 * median)
            if let largest, largest > threshold {
                for i in kept.indices.dropFirst() where kept[i].time - kept[i-1].time > threshold {
                    split.append(i)
                }
                split = Array(Set(split)).sorted()
            }
        }
        let span = (kept.last?.time ?? 0) - (kept.first?.time ?? 0)
        let rate = span > 0 ? Double(kept.count - 1) / span : nil
        points = kept
        breaks = split
        stats = .init(samples: kept.count, missing: input.count - kept.count,
                      minimum: kept.isEmpty ? nil : low, maximum: kept.isEmpty ? nil : high,
                      hertz: rate?.isFinite == true ? rate : nil, maxInterval: largest, medianInterval: median, gaps: split.count)
    }

    private func bound(_ time: Double, inclusive: Bool) -> Int {
        var a = 0, b = points.count
        while a < b {
            let mid = a + (b - a) / 2
            let t = points[mid].time
            if t < time || (inclusive && t == time) { a = mid + 1 } else { b = mid }
        }
        return a
    }

    public func nearest(to time: Double, within tolerance: Double) -> MonitorPoint? {
        guard !points.isEmpty, time.isFinite, tolerance >= 0 else { return nil }
        let i = bound(time, inclusive: true)
        var index = max(0, i - 1)
        if i < points.count, points[i].time - time < abs(points[index].time - time) { index = i }
        return abs(points[index].time - time) <= tolerance + 1e-9 ? points[index] : nil
    }

    public struct Interval: Equatable, Sendable {
        public let count: Int
        public let minimum: Double
        public let maximum: Double
        public let average: Double
    }

    /// Inclusive window over individual samples. Never average status codes or fill a gap.
    public func interval(_ range: ClosedRange<Double>) -> Interval? {
        let a = bound(range.lowerBound, inclusive: false)
        let b = bound(range.upperBound, inclusive: true)
        guard a < b, labels.isEmpty else { return nil }
        var low = Double.infinity, high = -Double.infinity, mean = 0.0
        for i in a..<b {
            let value = points[i].value
            low = min(low, value)
            high = max(high, value)
            mean += (value - mean) / Double(i - a + 1)
        }
        return Interval(count: b - a, minimum: low, maximum: high, average: mean)
    }

    /// Preserve first, last and both extrema in each pixel bucket, in actual observation order.
    public func plot(in range: ClosedRange<Double>, columns: Int) -> [[MonitorPoint]] {
        let start = bound(range.lowerBound, inclusive: false)
        let end = bound(range.upperBound, inclusive: true)
        guard start < end, columns > 0 else { return [] }
        let step = max(1e-12, (range.upperBound - range.lowerBound) / Double(columns))
        var result: [[MonitorPoint]] = []
        var i = start
        for limit in breaks.filter({ $0 > start && $0 < end }) + [end] {
            var run: [MonitorPoint] = []
            while i < limit {
                let first = i
                var low = i, high = i
                let edge = (floor((points[i].time - range.lowerBound) / step) + 1) * step + range.lowerBound
                i += 1
                while i < limit, points[i].time < edge {
                    if points[i].value < points[low].value { low = i }
                    if points[i].value > points[high].value { high = i }
                    i += 1
                }
                run.append(points[first])
                for j in [min(low, high), max(low, high)] where j > first && j < i - 1 {
                    run.append(points[j])
                }
                if i > first + 1 { run.append(points[i - 1]) }
            }
            result.append(run)
        }
        return result
    }
}

public enum MonitorError: LocalizedError {
    case invalid(String)

    public var errorDescription: String? {
        switch self { case .invalid(let reason): return reason }
    }
}

public struct MonitorPresets: Codable, Sendable {
    public struct Preset: Identifiable, Codable, Sendable {
        public let id: UUID
        public let name: String
        public let channels: [MonitorChannel]
    }

    public private(set) var items: [Preset] = []
    public init() {}

    public mutating func save(name input: String, channels: [MonitorChannel], replacing id: UUID? = nil) throws {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !channels.isEmpty else { throw MonitorError.invalid("Choose channels and enter a name.") }
        guard !items.contains(where: { $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame })
        else { throw MonitorError.invalid("This name is already in use.") }
        var seen = Set<String>()
        let preset = Preset(id: id ?? UUID(), name: name, channels: channels.filter { seen.insert($0.id).inserted })
        if let id, let index = items.firstIndex(where: { $0.id == id }) {
            items[index] = preset
        } else {
            items.append(preset)
        }
    }

    public mutating func remove(id: UUID) { items.removeAll { $0.id == id } }
}
