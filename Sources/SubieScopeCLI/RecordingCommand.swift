import Foundation
import SSMKit

enum RecordingCommand {
    private enum Action: String { case inspect, samples }

    private static let help = """
    usage: subiescope-cli recording inspect FILE [--json]
           subiescope-cli recording samples FILE [--column N] [--from SECONDS] [--to SECONDS]
                                                [--limit COUNT] [--json]
           \(CANSelection.thermal.usage)
           \(CANSelection.brakes.usage)
      inspect    List telemetry CSV columns, units, sample counts and duration.
      samples    List telemetry CSV rows within an inclusive time range, in seconds from the first recorded row.
      thermal    Summarize observed engine and CVT signals in a Forester SJ MY2017 classic candump log.
      brakes     Summarize brake flags, counters and raw pedal/pressure fields in a Forester SJ candump log.
                 Both CAN commands offer --csv for observations in time order, or --json for the summary.
      --column   Select a 1-based column number from inspect. Default: all columns.
      --limit    Maximum rows to print. Default: 100. Use 0 to print every match.
    In telemetry CSV samples, missing values appear as null in JSON and as empty fields in TSV.
    CAN output includes only recorded observations. Brake pressure bytes have no calibrated units.
    """

    private struct Options {
        let action: Action
        let file: URL
        let json: Bool
        let column: Int?
        let from: Double
        let to: Double
        let limit: Int

        init(_ arguments: [String]) {
            var args = arguments[...]
            guard let name = args.popFirst(), let action = Action(rawValue: name),
                  let path = args.popFirst(), !path.isEmpty, !path.hasPrefix("--") else { fail(help) }
            self.action = action
            file = URL(fileURLWithPath: path)
            var flags: [String: String] = [:]
            while let flag = args.popFirst() {
                guard flags[flag] == nil else { fail("duplicate recording option: \(flag)") }
                switch flag {
                case "--json":
                    flags[flag] = ""
                case "--column", "--from", "--to", "--limit":
                    guard action == .samples else { fail("\(flag) requires recording samples") }
                    guard let value = args.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
                        fail("\(flag) needs a value")
                    }
                    flags[flag] = value
                default:
                    fail("unknown recording option: \(flag)\n\(help)")
                }
            }
            json = flags["--json"] != nil
            if let raw = flags["--column"] {
                guard let index = Int(raw), index > 0 else { fail("--column needs a positive column number") }
                column = index
            } else {
                column = nil
            }
            from = Self.seconds(flags["--from"], flag: "--from") ?? 0
            to = Self.seconds(flags["--to"], flag: "--to") ?? .infinity
            guard from <= to else { fail("--from must be at or before --to") }
            guard let limit = Int(flags["--limit"] ?? "100"), limit >= 0 else {
                fail("--limit needs a non-negative integer")
            }
            self.limit = limit
        }

        private static func seconds(_ value: String?, flag: String) -> Double? {
            guard let value else { return nil }
            guard let seconds = Double(value), seconds.isFinite, seconds >= 0 else {
                fail("\(flag) needs a non-negative time in seconds")
            }
            return seconds
        }
    }

    private struct Column: Encodable {
        let index: Int
        let name: String
        let units: String
    }

    private struct ColumnSummary: Encodable {
        let index: Int
        let name: String
        let units: String
        let present: Int
        let missing: Int
    }

    private struct Inspection: Encodable {
        let rowCount: Int
        let durationSeconds: Double
        let columns: [ColumnSummary]
    }

    private struct Sample: Encodable {
        let timeSeconds: Double
        let values: [Double?]
    }

    private struct Selection: Encodable {
        let columns: [Column]
        let matchingRowCount: Int
        let truncated: Bool
        let samples: [Sample]
    }

    static func run(_ arguments: [String]) throws {
        if arguments == ["--help"] || arguments == ["help"] { print(help); return }
        if let command = arguments.first, let selection = CANSelection(rawValue: command) {
            try runCAN(arguments.dropFirst(), selection: selection)
            return
        }
        let options = Options(arguments)
        let log = try RecordedLog.load(options.file)
        guard !log.columns.isEmpty else { fail("no recorded measurement columns in \(options.file.lastPathComponent)") }
        let columns = log.columns.enumerated().map {
            Column(index: $0.offset + 1, name: $0.element.name, units: $0.element.units)
        }

        switch options.action {
        case .inspect:
            let summaries = columns.map { column in
                let present = log.values[column.index - 1].count(where: \.isFinite)
                return ColumnSummary(index: column.index, name: column.name, units: column.units,
                                     present: present, missing: log.rowCount - present)
            }
            if options.json {
                try printJSON(Inspection(rowCount: log.rowCount, durationSeconds: log.duration, columns: summaries))
            } else {
                print("\(log.rowCount) rows in \(log.duration) s")
                print("Column\tName\tUnits\tPresent\tMissing")
                for column in summaries {
                    print("\(column.index)\t\(column.name)\t\(column.units)\t\(column.present)\t\(column.missing)")
                }
            }
        case .samples:
            try printSamples(log, columns: columns, options: options)
        }
    }

    private static func printSamples(_ log: RecordedLog, columns: [Column], options: Options) throws {
        let selected: [Column]
        if let index = options.column {
            guard columns.indices.contains(index - 1) else { fail("no recording column \(index). List columns with recording inspect.") }
            selected = [columns[index - 1]]
        } else {
            selected = columns
        }
        let indexes = selected.map { $0.index - 1 }
        let window = options.from...options.to
        var matching = 0
        var samples: [Sample] = []
        if !options.json {
            print((["Time (s)"] + indexes.map { log.columns[$0].header }).joined(separator: "\t"))
        }
        for (row, seconds) in log.time.enumerated() where window.contains(seconds) {
            matching += 1
            guard options.limit == 0 || matching <= options.limit else { continue }
            let values: [Double?] = indexes.map { column in
                let value = log.values[column][row]
                return value.isFinite ? value : nil
            }
            if options.json {
                samples.append(Sample(timeSeconds: seconds, values: values))
            } else {
                print(([String(seconds)] + values.map { $0.map { String($0) } ?? "" }).joined(separator: "\t"))
            }
        }

        let truncated = options.limit != 0 && matching > options.limit
        if options.json {
            try printJSON(Selection(columns: selected, matchingRowCount: matching, truncated: truncated, samples: samples))
        } else if truncated {
            let notice = "Showing \(options.limit) of \(matching) rows. Use --limit 0 to print every match.\n"
            FileHandle.standardError.write(Data(notice.utf8))
        }
    }

    static func printJSON<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(value), as: UTF8.self))
    }
}
