import Foundation

/// Independent offline data. Importing a trip never changes the connection, poll plan or recording.
public struct MonitorRecording: Sendable {
    public let name: String
    public let duration: Double
    public let channels: [MonitorSeries]
    public let rows: Int
    public let warnings: [String]
    public let readCounts: [String: Int]
    public let pairs: [MonitorPair]
    public let rejected: [CANSessionSummary.Event]

    public func sharedIDs(with other: Self) -> [String] {
        let ids = Set(other.channels.map(\.id))
        return channels.map(\.id).filter(ids.contains)
    }

    public static func load(_ url: URL, isCAN: Bool, readSets: [ForesterSJReadSet] = []) throws -> Self {
        let source = url.resolvingSymlinksInPath()
        let attributes = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard attributes.isRegularFile == true else { throw MonitorError.invalid("Choose a regular recording file.") }
        if url.pathExtension.lowercased() == "ssif" { return try SSM4MonitorFile.load(url) }
        if isCAN { return try can(url, readSets: readSets) }
        guard let size = attributes.fileSize, size <= 64 * 1024 * 1024 else {
            throw MonitorError.invalid("Choose a CSV file of 64 MiB or less.")
        }
        let text = String(decoding: try Data(contentsOf: source), as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline)
        let separators = lines.first?.filter { $0 == "," || $0 == ";" || $0 == "\t" }.count ?? 0
        guard separators <= 1024, lines.count * max(1, separators) <= 12_000_000 else {
            throw MonitorError.invalid("This CSV is too large for Data Monitor. Choose a shorter recording.")
        }
        try Task.checkCancellation()
        return try csv(.parse(text), name: url.lastPathComponent)
    }

    static func csv(_ log: RecordedLog, name: String) throws -> Self {
        guard !log.time.isEmpty, !log.columns.isEmpty else {
            throw MonitorError.invalid("No timed CSV channels found.")
        }
        var used: [String: Int] = [:]
        var channels: [MonitorSeries] = []
        for (index, column) in log.columns.enumerated() {
            try Task.checkCancellation()
            let key = MonitorChannel.key("csv", column.name, column.units)
            used[key, default: 0] += 1
            let suffix = used[key] ?? 1
            let broadcast = column.name.hasPrefix("CAN · ")
            let label = broadcast ? String(column.name.dropFirst(6)) : column.name
            let channel = MonitorChannel(id: "\(key)#\(suffix)", name: label + (suffix > 1 ? " (\(suffix))" : ""),
                                         unit: column.units, group: broadcast ? "CAN" : "CSV")
            var points: [MonitorPoint] = []
            for (t, v) in zip(log.time, log.values[index]) {
                if !v.isFinite && log.observationRows { continue }
                points.append(.init(time: t, value: v))
            }
            channels.append(.init(channel: channel, points: points))
        }
        guard channels.contains(where: { !$0.points.isEmpty }) else {
            throw MonitorError.invalid("The CSV contains no numeric measurements.")
        }
        return Self(name: name, duration: log.duration, channels: channels, rows: log.rowCount,
                    warnings: [], readCounts: [:], pairs: [], rejected: [])
    }

    // Read each bounded importer window once and retain compact samples. Use a common origin even
    // when frames straddle a window boundary or arrive out of timestamp order.
    static func can(_ url: URL, readSets: [ForesterSJReadSet], limits: CANImportLimits = .init()) throws -> Self {
        let profile = try CANProfile.foresterSJ()
        var cursor = CANLogPosition.beginning
        var rows = 0, bad = 0, count = 0
        var first = Double.infinity, last = -Double.infinity
        var all: [String: [MonitorPoint]] = [:]
        var metadata: [String: MonitorChannel] = [:]
        var references: [String: String] = [:]
        while true {
            let window = try CANLogImporter.read(from: url, profile: profile, startAt: cursor, limits: limits,
                                                  shouldCancel: { Task.isCancelled })
            rows += window.statistics.framesRead
            bad += window.statistics.malformedLines + window.statistics.unsupportedFrames + window.statistics.dlcMismatchFrames
            count += window.statistics.observations
            guard count <= 6_000_000 else {
                throw MonitorError.invalid("More than six million observations. Open this file in Recorded Logs to browse in windows.")
            }
            if let origin = window.startTimestamp, let end = window.endTimestamp {
                first = min(first, origin)
                last = max(last, end)
                for series in window.series {
                    try Task.checkCancellation()
                    let id = MonitorChannel.key("can", series.id, series.signal.unit ?? "")
                    let bus = String(format: "0x%03X", series.messageID)
                    metadata[id] = MonitorChannel(id: id, name: series.signal.name, unit: series.signal.unit ?? "",
                                                  group: "CAN · \(bus) · \(series.interface)")
                    if !series.isExtended && series.interface == "openport" {
                        references["\(bus)/\(series.signal.name)"] = id
                    }
                    for p in series.points {
                        let value = p.isOutsideDeclaredRange ? Double.nan : p.value
                        all[id, default: []].append(.init(time: p.timestamp, value: value, line: p.sourceLine))
                    }
                }
            }
            guard metadata.count <= 1024 else { throw MonitorError.invalid("Too many CAN channels.") }
            guard window.isTruncated else { break }
            guard let next = window.nextPosition else { throw CANImportError.invalidPosition }
            cursor = next
        }
        guard rows > 0, first.isFinite, last.isFinite else { throw MonitorError.invalid("No CAN data frames found.") }
        var traces: [MonitorSeries] = []
        for channel in metadata.values.sorted(by: { ($0.group, $0.name) < ($1.group, $1.name) }) {
            try Task.checkCancellation()
            let samples = all.removeValue(forKey: channel.id) ?? []
            traces.append(.init(channel: channel, points: samples.map {
                MonitorPoint(time: $0.time - first, value: $0.value, line: $0.line)
            }))
        }
        var warnings = bad == 0 ? [] : ["\(bad) malformed, unsupported or wrong-length frames."]
        var counts: [String: Int] = [:]
        var rejected: [CANSessionSummary.Event] = []
        var pairs: [MonitorPair] = []
        if CANSessionSummary.companionJournal(for: url) != nil {
            let journal = try CANSessionSummary.load(from: url, includeReadResults: true, frameBounds: first...last)
            counts = journal.readStatusCounts
            if journal.state != .complete {
                warnings.append(journal.faultMessage ?? journal.readSetWarning ?? "Session \(journal.state.rawValue).")
            }
            let events = journal.readResults ?? []
            rejected = events.filter { $0.readSetStatus != "read" && $0.readSetStatus != "identified" }
            if !events.isEmpty {
                // Replies and raw CAN frames share an adapter clock, but their final timestamps can differ.
                for event in events where !event.estimatedAdapterTime {
                    if let stamp = event.adapterTimeMicroseconds { last = max(last, Double(stamp) / 1_000_000) }
                }
                let modules = MonitorModuleSignals(events: events, sets: readSets, start: first, end: last)
                traces = modules.traces + traces
                warnings += modules.warnings
                pairs = modules.pairs(references: references, traces: traces)
            }
        }
        guard !traces.isEmpty else { throw MonitorError.invalid("No Forester SJ channels were decoded.") }
        return Self(name: url.lastPathComponent, duration: last - first, channels: traces, rows: rows,
                    warnings: warnings, readCounts: counts, pairs: pairs, rejected: rejected)
    }
}
