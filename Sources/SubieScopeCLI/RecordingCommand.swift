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
           \(rawUsage)
           \(sessionUsage)
      inspect    List telemetry CSV columns, units, sample counts and duration.
      samples    List telemetry CSV rows within an inclusive time range, in seconds from the first recorded row.
      thermal    Summarize observed engine and CVT signals in a Forester SJ MY2017 classic candump log.
      brakes     Summarize brake flags, counters and raw pedal/pressure fields in a Forester SJ candump log.
                 Thermal and brake reports offer --csv for observations or --json for the summary.
      frames     Stream original classic CAN data frames as CSV, including unknown IDs.
      session    Inspect a combined CAN recording and its diagnostic event journal.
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
        if arguments.first == "session" {
            try inspectSession(arguments.dropFirst())
            return
        }
        if arguments.first == "frames" {
            try runRawCAN(arguments.dropFirst())
            return
        }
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

    private static let rawUsage = "subiescope-cli recording frames FILE [--id HEX] [--bus NAME] [--dlc BYTES]"
    private static let sessionUsage = "subiescope-cli recording session FILE [--reads] [--json]"

    private static func inspectSession(_ arguments: ArraySlice<String>) throws {
        if arguments.elementsEqual(["--help"]) {
            print(sessionUsage)
            print("Open either the .can.log or .events.jsonl file saved by the recorder.")
            print("--reads includes individual module results, diagnostic identifiers and raw replies.")
            return
        }
        guard let path = arguments.first, !path.isEmpty, !path.hasPrefix("--") else { fail(sessionUsage) }
        let flags = Array(arguments.dropFirst())
        guard Set(flags).count == flags.count, Set(flags).isSubset(of: ["--json", "--reads"]) else { fail(sessionUsage) }
        let summary = try CANSessionSummary.load(from: URL(fileURLWithPath: path), includeReadResults: flags.contains("--reads"))
        if flags.contains("--json") {
            try printJSON(summary)
        } else {
            print("CAN session \(summary.name.debugDescription): \(summary.state.rawValue)")
            print("Raw frames: \(summary.frameCount.map(String.init) ?? "companion file missing")")
            for (kind, count) in summary.eventCounts.sorted(by: { $0.key < $1.key }) {
                print("\(kind.debugDescription)\t\(count)")
            }
            for (status, count) in summary.readStatusCounts.sorted(by: { $0.key < $1.key }) {
                print("Module \(status.debugDescription)\t\(count)")
            }
            for event in summary.readResults ?? [] {
                let fields = [event.ecuFamily, event.diagnosticCode, event.readSetStatus, event.readSetTitle,
                              event.text, event.route, event.payloadHex]
                print(fields.map { $0 ?? "—" }.joined(separator: "\t"))
            }
            if let warning = summary.faultMessage ?? summary.readSetWarning { print(warning) }
            if summary.incompleteLastEvent { print("The journal ends with an incomplete event.") }
        }
    }

    private static func runRawCAN(_ arguments: ArraySlice<String>) throws {
        if arguments.elementsEqual(["--help"]) {
            print(rawUsage)
            print("Use three hex digits for standard IDs or eight for extended IDs. CSV follows the original file order.")
            return
        }
        var args = arguments
        guard let path = args.popFirst(), !path.isEmpty, !path.hasPrefix("--") else { fail(rawUsage) }
        var id: (value: UInt32, extended: Bool)?
        var bus: String?
        var dlc: Int?
        while let flag = args.popFirst() {
            guard let value = args.popFirst(), !value.isEmpty, !value.hasPrefix("--") else { fail(rawUsage) }
            switch flag {
            case "--id" where id == nil:
                let digits = value.lowercased().hasPrefix("0x") ? String(value.dropFirst(2)) : value
                let extended = digits.utf8.count == 8
                guard (digits.utf8.count == 3 || extended),
                      digits.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                      let number = UInt32(digits, radix: 16), number <= (extended ? 0x1FFFFFFF : 0x7FF) else {
                    fail("--id expects three hex digits (standard) or eight (extended)")
                }
                id = (number, extended)
            case "--bus" where bus == nil:
                bus = value
            case "--dlc" where dlc == nil:
                guard let count = Int(value), (0...8).contains(count) else { fail("--dlc expects 0 through 8 data bytes") }
                dlc = count
            default: fail(rawUsage)
            }
        }
        print("timestamp,source_line,bus,can_id,id_width_bits,dlc,payload")
        try CANLogImporter.forEachRawFrame(from: URL(fileURLWithPath: path)) { observation in
            let frame = observation.frame
            if let id, frame.messageID != id.value || frame.isExtended != id.extended { return }
            if let bus, frame.interface != bus { return }
            if let dlc, frame.payload.count != dlc { return }
            let hex = String(format: frame.isExtended ? "%08X" : "%03X", frame.messageID)
            print("\(observation.timestampText),\(observation.sourceLine),\(frame.interface),\(hex),\(frame.isExtended ? 29 : 11),\(frame.payload.count),\(observation.payloadHex)")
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
