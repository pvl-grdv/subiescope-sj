import Foundation

/// Native reader for the single-list SSM4 28.6 format verified by tools/decode_ssm4_monitor.py.
/// All offsets refer to the supplied files. Reject unknown status bits and unsupported layouts.
enum SSM4MonitorFile {
    private static func check(_ valid: Bool, _ context: String) throws {
        if !valid { throw MonitorError.invalid("Unsupported or inconsistent SSM4 recording (\(context)).") }
    }

    private struct Bytes {
        let data: [UInt8]

        init(_ url: URL, tag: [UInt8]) throws {
            let file = url.resolvingSymlinksInPath()
            let info = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true, let length = info.fileSize, (71...64 * 1024 * 1024).contains(length)
            else { throw MonitorError.invalid("Invalid \(url.pathExtension) file size or type.") }
            data = Array(try Data(contentsOf: file))
            try check(data.count == length, "file size changed")
            try check(try u32(0) == 63 && data[4..<7].elementsEqual(tag), url.pathExtension)
        }

        func uint(_ offset: Int, _ count: Int) throws -> UInt64 {
            guard offset >= 0 && offset <= data.count - count else { throw MonitorError.invalid("Truncated SSM4 file.") }
            var n: UInt64 = 0
            for i in 0..<count { n |= UInt64(data[offset + i]) << (8 * i) }
            return n
        }

        func u32(_ offset: Int) throws -> Int { try Int(uint(offset, 4)) }
        func i32(_ offset: Int) throws -> Double { try Double(Int32(bitPattern: UInt32(u32(offset)))) }
        func name(_ cursor: inout Int, end: Int) throws -> String {
            let count = try u32(cursor)
            cursor += 4
            guard cursor + count <= end, count <= 65536,
                  let text = String(bytes: data[cursor..<(cursor + count)], encoding: .windowsCP1252)
            else { throw MonitorError.invalid("Unsupported SSM4 channel text.") }
            cursor += count
            return text
        }
    }

    private struct Field {
        let channel: MonitorChannel
        let labels: [Int: String]
        let bits: Int
        let signed: Bool
        let multiplier: Double
        let divisor: Double
        let offset: Double
        let scale: Double

        init(_ f: Bytes, cursor: inout Int, number: Int, family: Int, end: Int) throws {
            try check(try f.uint(cursor, 2) == UInt64(number), "channel order")
            cursor += 6
            let name = try f.name(&cursor, end: end)
            try check(try f.u32(cursor) == 0, "secondary name")
            cursor += 8
            let unit = try f.name(&cursor, end: end)
            try check(try f.u32(cursor) == 0, "secondary unit")
            let meta = cursor + 4
            let kind = try f.uint(meta, 1)
            let places = try f.uint(meta + 1, 1)
            multiplier = try f.i32(meta + 2)
            divisor = try f.i32(meta + 6)
            offset = try f.i32(meta + 10)
            let sign = try f.uint(meta + 16, 1)
            bits = try Int(f.uint(meta + 17, 2))
            try check((kind == 1 || kind == 2) && sign <= 1 && (1...32).contains(bits) && places <= 9 && divisor > 0,
                      "channel descriptor")
            signed = sign == 1
            scale = pow(10.0, Double(places))
            var table: [Int: String] = [:]
            if kind == 1 {
                cursor = try meta + 55 + f.u32(meta + 23)
                let count = try f.u32(cursor)
                cursor += 4
                try check(count > 0 && count <= min(65536, (end - cursor) / 12), "state count")
                for _ in 0..<count {
                    cursor += 4
                    let label = try f.name(&cursor, end: end)
                    let value = try f.u32(cursor)
                    try check(table[value] == nil, "duplicate state")
                    table[value] = label
                    cursor += 4
                }
                try check(try f.u32(cursor) == 0, "state trailer")
                cursor += 4
            } else {
                cursor = meta + 63
            }
            try check(cursor <= end, "definition boundary")
            labels = table
            let id = table.isEmpty
                ? MonitorChannel.factoryKey(family: String(family), number: String(number), name: name, unit: unit)
                : MonitorChannel.key("ssif", String(family), String(number), name, unit)
            channel = .init(id: id,
                            name: name, unit: unit, group: "SSM4 · \(family) · #\(number)")
        }

        func value(_ raw: Int) throws -> Double {
            try check(raw < 1 << bits, "value width")
            if !labels.isEmpty {
                try check(labels[raw] != nil, "unknown state")
                return Double(raw)
            }
            let n = signed && raw >= (1 << (bits - 1)) ? raw - (1 << bits) : raw
            return (Double(n) * multiplier / divisor + offset) / scale
        }
    }

    static func load(_ url: URL) throws -> MonitorRecording {
        let stem = url.deletingPathExtension()
        let f = try Bytes(url, tag: [0x0E, 0x10, 0x55])
        let times = try Bytes(stem.appendingPathExtension("SDTI"), tag: [0, 0x10, 0])
        let info = try Bytes(stem.appendingPathExtension("SDCI"), tag: [0, 0x10, 0x5D])
        let family = try info.u32(75), width = try info.u32(79), count = try info.u32(83)
        let first = try info.u32(87), last = try info.u32(91)
        try check(try info.u32(67) == 24 && info.u32(71) == 1 && (1...1024).contains(width)
                  && count > 0 && count * width <= 6_000_000, "capture dimensions")
        try check(try times.u32(67) == 4 + 4 * count && times.u32(71) == count &&
                  75 + 4 * count <= times.data.count && times.u32(75) == first && times.u32(71 + 4 * count) == last,
                  "timestamp index")
        let defs = try f.u32(75), ids = try f.u32(83), data = try f.u32(87)
        let entries = try f.u32(91), footer = 95 + 8 * entries
        try check(try f.u32(79) == 1 && f.u32(71) == footer + 8 && footer + 8 <= defs && defs + 12 <= ids
                  && ids + 4 + 2 * width == data && data < f.data.count && f.u32(ids) == width, "single-list directory")
        try check(try f.u32(defs) == ids - defs - 8 && f.u32(defs + 4) == width, "definitions")
        let stats = try f.u32(footer), end = try f.u32(footer + 4), stride = 4 + 8 * width
        let start = data + 4
        try check(try f.u32(data) == count && start + stride * count == stats && stats + 24 * width == end
                  && end <= f.data.count, "sample boundaries")
        for i in 0..<entries {
            let position = try f.u32(99 + 8 * i)
            try check(try position >= start && position < stats && (position - start) % stride == 0
                      && f.u32(position) == f.u32(95 + 8 * i), "seek index")
        }
        var seen = Set<Int>(), fields: [Field] = []
        var cursor = defs + 8
        for j in 0..<width {
            let n = try Int(f.uint(ids + 4 + 2 * j, 2))
            try check(seen.insert(n).inserted, "duplicate channel")
            fields.append(try Field(f, cursor: &cursor, number: n, family: family, end: ids - 4))
        }
        try check(cursor == ids - 4, "definition trailer")
        var previous = first
        var stamps: [Double] = []
        for row in 0..<count {
            let tick = try times.u32(75 + row * 4)
            try check(try f.u32(start + row * stride) == tick && tick >= previous, "row timestamp")
            stamps.append(Double(tick - first) / 1000)
            previous = tick
        }
        var traces: [MonitorSeries] = []
        for (j, field) in fields.enumerated() {
            var samples: [MonitorPoint] = []
            samples.reserveCapacity(count)
            var sum = 0.0, low = Double.infinity, high = -Double.infinity
            for (row, time) in stamps.enumerated() {
                if row % 4096 == 0 { try Task.checkCancellation() }
                let offset = start + row * stride + 4 + j * 8
                try check(try f.u32(offset) == 0, "sample status")
                let value = try field.value(f.u32(offset + 4))
                sum += value
                low = min(low, value)
                high = max(high, value)
                samples.append(.init(time: time, value: value, line: row + 1))
            }
            if field.labels.isEmpty {
                for (i, computed) in [high, low, sum / Double(count)].enumerated() {
                    let saved = try Double(bitPattern: f.uint(stats + j * 24 + i * 8, 8))
                    try check(saved.isFinite && abs(saved - computed) <= 1e-9 * max(1, abs(computed), abs(saved)), "numeric summary")
                }
            }
            traces.append(.init(channel: field.channel, points: samples, labels: field.labels))
        }
        return MonitorRecording(name: url.lastPathComponent, duration: Double(last - first) / 1000,
                                channels: traces, rows: count, warnings: [], readCounts: [:], pairs: [], rejected: [])
    }
}
