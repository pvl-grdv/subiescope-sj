import Foundation
import SSMKit

enum MonitorCommand {
    private static let usage = """
    usage: subiescope-cli monitor TRIP [--compare TRIP] [--source SSM4_PATH] [--json] [--samples]
    Inspect CSV, SSM4 .SSIF or Forester SJ candump files offline. Use --source for module replies
    in a companion .events.jsonl. Pairs are measured within each CAN recording only.
    """

    private struct Column: Encodable {
        let channel: MonitorChannel
        let stats: MonitorSeries.Statistics
        let labels: [Int: String]?
        let points: [MonitorPoint]?
    }

    private struct Trip: Encodable {
        let name: String
        let duration: Double
        let rows: Int
        let channels: [Column]
        let readCounts: [String: Int]
        let rejected: [CANSessionSummary.Event]
        let pairs: [MonitorPair]
        let warnings: [String]

        init(_ trip: MonitorRecording, samples: Bool) {
            name = trip.name
            duration = trip.duration
            rows = trip.rows
            channels = trip.channels.map { Column(channel: $0.channel, stats: $0.stats, labels: $0.labels.isEmpty ? nil : $0.labels, points: samples ? $0.points : nil) }
            readCounts = trip.readCounts
            rejected = trip.rejected
            pairs = trip.pairs
            warnings = trip.warnings
        }
    }

    private struct Report: Encodable {
        let trips: [Trip]
        let sharedIDs: [String]
    }

    static func run(_ args: [String]) throws {
        if args == ["--help"] { print(usage); return }
        var rest = args[...]
        guard let first = rest.popFirst(), !first.hasPrefix("--") else { throw MonitorError.invalid(usage) }
        var compare: String?
        var source: String?
        var json = false, samples = false
        while let key = rest.popFirst() {
            if key == "--samples", !samples { samples = true; continue }
            if key == "--json", !json { json = true; continue }
            guard let value = rest.popFirst(), !value.hasPrefix("--") else { throw MonitorError.invalid(usage) }
            switch key {
            case "--compare" where compare == nil: compare = value
            case "--source" where source == nil: source = value
            default: throw MonitorError.invalid(usage)
            }
        }
        var sets: [ForesterSJReadSet] = []
        if let source {
            let db = try SSM4Installation(sourceURL: URL(fileURLWithPath: source))
            if let profile = db.preferredProfile { sets = try db.catalog(for: profile.id).foresterSJReadSets }
            guard !sets.isEmpty else { throw MonitorError.invalid("No qualified Forester SJ read sets in this source.") }
        }
        let trips = try [first, compare].compactMap { $0 }.map { path in
            let url = URL(fileURLWithPath: path)
            let ext = url.pathExtension.lowercased()
            guard ["csv", "ssif", "can", "log", "candump"].contains(ext) else { throw MonitorError.invalid(usage) }
            return try MonitorRecording.load(url, isCAN: !["csv", "ssif"].contains(ext), readSets: sets)
        }
        let shared = trips.count == 2 ? trips[0].sharedIDs(with: trips[1]) : []
        if samples && (!json || trips.flatMap(\.channels).reduce(0, { $0 + $1.stats.samples }) > 250_000) {
            throw MonitorError.invalid("--samples requires --json and at most 250,000 observations.")
        }
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try encoder.encode(Report(trips: trips.map { Trip($0, samples: samples) }, sharedIDs: shared)), as: UTF8.self))
            return
        }
        for trip in trips {
            print("\(trip.name) · \(trip.rows) rows · \(trip.duration) s · \(trip.pairs.count) CAN pairs · \(trip.rejected.count) refusals")
            for warning in trip.warnings { print(warning) }
            for series in trip.channels {
                let stats = series.stats
                let rate = stats.hertz.map { String(format: "%.2f Hz", $0) } ?? "—"
                print("\(series.channel.group) · \(series.channel.name) [\(series.channel.unit)] · \(stats.samples) samples · \(rate) · \(stats.gaps) gaps")
            }
        }
        if trips.count > 1 { print("\(shared.count) matching channels") }
    }
}
