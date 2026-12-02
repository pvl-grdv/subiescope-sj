import Foundation

/// A timed recording from SubieScope, RomRaider, or the SubaruKit research exporters.
///
/// Wide CSV stores one timestamp and any measurements present on that row.
/// SubaruKit's OBD baseline CSV stores one PID response per row.
public struct RecordedLog: Sendable {
    public struct Column: Sendable, Hashable {
        public var header: String
        public var name: String
        public var units: String
    }

    /// OpenPort trip rows contain only measurements observed at that timestamp.
    public var observationRows = false
    static let observationTimeHeader = "Observation Time (msec)"
    public var columns: [Column]
    /// Seconds since the first row.
    public var time: [Double]
    /// values[column][row]; NaN where a numeric measurement is missing.
    public var values: [[Double]]

    public var duration: Double { time.last ?? 0 }
    public var rowCount: Int { time.count }

    /// Index of the last row at or before `t` (binary search).
    public func row(at t: Double) -> Int {
        guard !time.isEmpty else { return 0 }
        var lo = 0, hi = time.count - 1
        if t < time[0] { return 0 }
        if t >= time[hi] { return hi }
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if time[mid] <= t { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    public static func load(_ url: URL) throws -> RecordedLog {
        let data = try Data(contentsOf: url)
        let text = String(decoding: data, as: UTF8.self)
        return parse(text)
    }

    public static func parse(_ text: String) -> RecordedLog {
        let lines = text.split(whereSeparator: \.isNewline)
        guard let first = lines.first else { return RecordedLog(columns: [], time: [], values: []) }
        let headerLine = first.first == "\u{FEFF}" ? first.dropFirst() : first
        let separator = delimiter(in: headerLine)
        let header = split(headerLine, separator)
        let fields = header.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        if let baseline = BaselineFields(fields) {
            return parseBaseline(lines.dropFirst(), separator: separator, fields: baseline)
        }

        let seconds = ["time (s)", "time (sec)", "time (seconds)", "elapsed_s"]
        let scale = fields.first.map { seconds.contains($0) } == true ? 1.0 : 1000.0
        let decimalComma = separator == ";"
        let columns = header.dropFirst().map(parseHeader)
        var time: [Double] = []
        var values = Array(repeating: [Double](), count: columns.count)
        var previousClock: Double?
        var dayOffset = 0.0
        for line in lines.dropFirst() {
            let cells = split(line, separator)
            guard let first = cells.first else { continue }
            let t: Double
            if let elapsed = number(first, decimalComma: decimalComma) {
                t = elapsed / scale
            } else if let clock = clockSeconds(first) {
                if let previousClock, previousClock - clock > 43_200 { dayOffset += 86_400 }
                previousClock = clock
                t = dayOffset + clock
            } else {
                continue   // RomRaider can repeat its header row.
            }
            guard abs(t) < maximumElapsedSeconds else { continue }
            time.append(t)
            for i in columns.indices {
                let v = i + 1 < cells.count ? number(cells[i + 1], decimalComma: decimalComma) : nil
                values[i].append(v ?? .nan)
            }
        }
        var log = normalized(columns: columns, time: time, values: values)
        log.observationRows = fields.first == observationTimeHeader.lowercased()
        return log
    }

    // Representable as integer milliseconds in recording and playback tools.
    private static let maximumElapsedSeconds = Double(Int.max / 1000)

    private struct BaselineFields {
        let time: Int
        let pid: Int
        let name: Int
        let value: Int
        let unit: Int
        var lastIndex: Int { max(time, pid, name, value, unit) }

        init?(_ header: [String]) {
            // The research CSV includes a UTC column and retains each response's separate elapsed time.
            guard header.contains("utc"),
                  let time = header.firstIndex(of: "elapsed_s"), let pid = header.firstIndex(of: "pid"),
                  let name = header.firstIndex(of: "name"), let value = header.firstIndex(of: "value"),
                  let unit = header.firstIndex(of: "unit") else { return nil }
            (self.time, self.pid, self.name, self.value, self.unit) = (time, pid, name, value, unit)
        }
    }

    private static func parseBaseline(_ lines: ArraySlice<Substring>, separator: Character,
                                      fields: BaselineFields) -> RecordedLog {
        var columns: [Column] = []
        var indices: [UInt8: Int] = [:]
        var time: [Double] = []
        var observations: [(column: Int, value: Double)] = []
        let decimalComma = separator == ";"
        for line in lines {
            let cells = split(line, separator)
            guard cells.count > fields.lastIndex,
                  let t = number(cells[fields.time], decimalComma: decimalComma),
                  (0..<maximumElapsedSeconds).contains(t) else { continue }
            let pid = cells[fields.pid].trimmingCharacters(in: .whitespaces).uppercased()
            guard let code = UInt8(pid, radix: 16),
                  String(format: "%02X", Int(code)) == pid else { continue }
            let name = cells[fields.name].trimmingCharacters(in: .whitespaces)
            let units = cells[fields.unit].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            let label = "\(name) [PID \(pid)]"
            let header = units.isEmpty ? label : "\(label) (\(units))"
            let column: Int
            if let existing = indices[code] {
                // The baseline exporter uses a fixed definition per PID. An inconsistent row is unusable.
                guard columns[existing].header == header else { continue }
                column = existing
            } else {
                column = columns.count
                indices[code] = column
                columns.append(Column(header: header, name: label, units: units))
            }
            time.append(t)
            observations.append((column, number(cells[fields.value], decimalComma: decimalComma) ?? .nan))
        }
        var values = columns.map { _ in Array(repeating: Double.nan, count: time.count) }
        for (row, observation) in observations.enumerated() {
            values[observation.column][row] = observation.value
        }
        return normalized(columns: columns, time: time, values: values)
    }

    private static func normalized(columns: [Column], time: [Double], values: [[Double]]) -> RecordedLog {
        guard let first = time.first else { return RecordedLog(columns: columns, time: time, values: values) }
        if !zip(time, time.dropFirst()).contains(where: { $0 > $1 }) {
            return RecordedLog(columns: columns, time: time.map { $0 - first }, values: values)
        }
        // A row may arrive out of order. Preserve its values and maintain file order at equal times.
        let order = time.indices.sorted { time[$0] < time[$1] }
        let start = time[order[0]]
        return RecordedLog(columns: columns, time: order.map { time[$0] - start },
                           values: values.map { column in order.map { column[$0] } })
    }

    /// "Engine Speed (rpm)" or "Engine Speed [rpm]" -> ("Engine Speed", "rpm").
    static func parseHeader(_ header: String) -> Column {
        let h = header.trimmingCharacters(in: .whitespaces)
        let opening: Character
        switch h.last {
        case ")": opening = "("
        case "]": opening = "["
        default: return Column(header: h, name: h, units: "")
        }
        guard let open = h.lastIndex(of: opening) else { return Column(header: h, name: h, units: "") }
        let name = h[..<open].trimmingCharacters(in: .whitespaces)
        let units = h[h.index(after: open)..<h.index(before: h.endIndex)].trimmingCharacters(in: .whitespaces)
        return Column(header: h, name: name.isEmpty ? h : name, units: units)
    }

    static func number(_ field: String, decimalComma: Bool) -> Double? {
        var f = field.trimmingCharacters(in: .whitespaces)
        if f.isEmpty { return nil }
        if decimalComma { f = f.replacingOccurrences(of: ",", with: ".") }
        guard let value = Double(f), value.isFinite else { return nil }
        return value
    }

    /// "21:45:03.125" -> seconds since midnight
    static func clockSeconds(_ field: String) -> Double? {
        let parts = field.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]),
              let s = Double(parts[2].replacingOccurrences(of: ",", with: ".")),
              0..<24 ~= h, 0..<60 ~= m, 0..<60 ~= s else { return nil }
        return h * 3600 + m * 60 + s
    }

    private static func delimiter(in header: Substring) -> Character {
        var quoted = false
        for character in header {
            if character == "\"" { quoted.toggle() }
            if !quoted, character == "," || character == ";" { return character }
        }
        return ","
    }

    static func split(_ line: Substring, _ separator: Character) -> [String] {
        var fields: [String] = []
        var current = ""
        var quoted = false
        var index = line.startIndex
        while index < line.endIndex {
            let character = line[index]
            index = line.index(after: index)
            if character == "\"" {
                if quoted, index < line.endIndex, line[index] == "\"" {
                    current.append("\"")
                    index = line.index(after: index)
                } else {
                    quoted.toggle()
                }
            } else if character == separator && !quoted {
                fields.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        fields.append(current)
        return fields
    }
}
