import Foundation

/// A bounded classic-candump importer. Call on a worker task, never on the UI actor.
/// It opens the supplied file for reading only and never opens an adapter or CAN socket.
public enum CANLogImporter {
    public static func read(from url: URL, profile: CANProfile, startAt start: CANLogPosition = .beginning,
                            limits: CANImportLimits = .init(),
                            shouldCancel: @Sendable () -> Bool = { false }) throws -> CANRecording {
        try limits.validate()
        return try withCapture(url, startAt: start, shouldCancel: shouldCancel) { size, readChunk in
            try read(sourceName: url.lastPathComponent, sourceByteCount: size, profile: profile, startAt: start,
                     limits: limits, shouldCancel: shouldCancel, readChunk: readChunk)
        }
    }

    private static func withCapture<T>(_ url: URL, startAt start: CANLogPosition, shouldCancel: @Sendable () -> Bool,
                                       use: (Int, (Int) throws -> Data) throws -> T) throws -> T {
        try checkCancellation(shouldCancel)
        // Opening a FIFO can block before a reader has a chance to check cancellation.
        // Inspect the resolved target first, accepting a symlink only when its target is a regular file.
        guard url.isFileURL else { throw CANImportError.unsupportedFileType }
        let resolvedURL = url.resolvingSymlinksInPath()
        let attributes = try resolvedURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard attributes.isRegularFile == true, let size = attributes.fileSize else {
            throw CANImportError.unsupportedFileType
        }
        guard start.byteOffset <= size else { throw CANImportError.invalidPosition }
        try checkCancellation(shouldCancel)
        let handle = try FileHandle(forReadingFrom: resolvedURL)
        defer { try? handle.close() }
        if start.byteOffset != 0 { try handle.seek(toOffset: UInt64(start.byteOffset)) }
        return try use(size) { count in
            try handle.read(upToCount: count) ?? Data()
        }
    }

    /// In-memory entry point for generated fixtures and small user-provided data. File import streams instead.
    public static func read(data: Data, sourceName: String = "CAN recording", profile: CANProfile,
                            startAt start: CANLogPosition = .beginning, limits: CANImportLimits = .init(),
                            shouldCancel: @Sendable () -> Bool = { false }) throws -> CANRecording {
        guard start.byteOffset <= data.count else { throw CANImportError.invalidPosition }
        var offset = start.byteOffset
        return try read(sourceName: sourceName, sourceByteCount: data.count, profile: profile,
                        startAt: start, limits: limits, shouldCancel: shouldCancel) { count in
            let end = min(data.count, offset + count)
            defer { offset = end }
            return data.subdata(in: offset..<end)
        }
    }

    private static func read(sourceName: String, sourceByteCount: Int, profile: CANProfile, startAt start: CANLogPosition,
                             limits: CANImportLimits, shouldCancel: @Sendable () -> Bool,
                             readChunk: (Int) throws -> Data) throws -> CANRecording {
        try limits.validate()
        try checkCancellation(shouldCancel)
        var builder = try Builder(profile: profile, limits: limits)
        let remaining = sourceByteCount - start.byteOffset
        let byteCount = min(remaining, limits.maximumInputBytes)
        let result = try scan(startAt: start, byteCount: byteCount, includesEndOfFile: byteCount == remaining,
                              limits: limits, shouldCancel: shouldCancel, readChunk: readChunk) { bytes, oversized, line in
            builder.consumeLine(bytes, oversized: oversized, sourceLine: line)
            return !builder.stopped
        }
        if !builder.stopped && byteCount < remaining { builder.truncationReasons.append(.inputByteLimit) }
        builder.statistics.bytesRead = result.bytesRead
        return try builder.finish(sourceName: sourceName, startAt: start, endAt: result.end,
                                  shouldCancel: shouldCancel)
    }

    /// Stream original classic data frames in source order, independent of a decoding profile or preview limits.
    public static func forEachRawFrame(from url: URL, shouldCancel: @Sendable () -> Bool = { false },
                                       visit: (CANRawFrameObservation) throws -> Void) throws {
        _ = try scanRaw(from: url, startAt: .beginning, through: nil, shouldCancel: shouldCancel) { frame in
            try visit(frame)
            return true
        }
    }

    /// Read a bounded page for one inventory row in the current recording window.
    public static func readRawPage(from url: URL, entry: CANInventoryEntry, startAt start: CANLogPosition = .beginning,
                                   through end: CANLogPosition, pageSize: Int = 250,
                                   shouldCancel: @Sendable () -> Bool = { false }) throws -> CANRawFramePage {
        guard pageSize > 0 else { throw CANImportError.invalidLimits }
        var frames = [CANRawFrameObservation]()
        let position = try scanRaw(from: url, startAt: start, through: end, shouldCancel: shouldCancel) { observation in
            let frame = observation.frame
            guard frame.interface == entry.interface, frame.messageID == entry.messageID,
                  frame.isExtended == entry.isExtended, frame.payload.count == entry.actualDLC else { return true }
            guard frames.count < pageSize else { return false }
            frames.append(observation)
            return true
        }
        return CANRawFramePage(frames: frames, nextPosition: position == end ? nil : position)
    }

    private static func scanRaw(from url: URL, startAt start: CANLogPosition, through end: CANLogPosition?,
                                shouldCancel: @Sendable () -> Bool,
                                visit: (CANRawFrameObservation) throws -> Bool) throws -> CANLogPosition {
        try withCapture(url, startAt: start, shouldCancel: shouldCancel) { size, readChunk in
            let stop = end?.byteOffset ?? size
            guard start.byteOffset <= stop, stop <= size else { throw CANImportError.invalidPosition }
            let result = try scan(startAt: start, byteCount: stop - start.byteOffset, includesEndOfFile: stop == size,
                                  limits: .init(), shouldCancel: shouldCancel, readChunk: readChunk) { bytes, oversized, line in
                guard !oversized, case .frame(let frame, _, let text) = parse(bytes) else { return true }
                return try visit(.init(frame: frame, timestampText: text, sourceLine: line))
            }
            return result.end
        }
    }

    private static func scan(startAt start: CANLogPosition, byteCount: Int, includesEndOfFile: Bool,
                             limits: CANImportLimits, shouldCancel: @Sendable () -> Bool,
                             readChunk: (Int) throws -> Data,
                             consume: ([UInt8], Bool, Int) throws -> Bool) throws -> (end: CANLogPosition, bytesRead: Int) {
        var pending = [UInt8]()
        pending.reserveCapacity(min(limits.maximumLineBytes, 1024))
        var oversized = false
        var bytesRead = 0
        var position = start

        // Keep at most one bounded line and one bounded read chunk, not the original file contents.
        while bytesRead < byteCount {
            try checkCancellation(shouldCancel)
            let chunk = try readChunk(min(limits.chunkSize, byteCount - bytesRead))
            if chunk.isEmpty { throw CANImportError.invalidPosition }
            for byte in chunk {
                bytesRead += 1
                if bytesRead % 4096 == 0 { try checkCancellation(shouldCancel) }
                if byte == 10 {
                    let line = position.precedingLines + 1
                    guard try consume(pending, oversized, line) else { return (position, bytesRead) }
                    position = .init(byteOffset: start.byteOffset + bytesRead, precedingLines: line)
                    pending.removeAll(keepingCapacity: true)
                    oversized = false
                } else if pending.count < limits.maximumLineBytes {
                    pending.append(byte)
                } else { oversized = true }
            }
        }
        // At a byte limit, leave the partial line for the next window. A final line can omit its newline.
        if includesEndOfFile && (!pending.isEmpty || oversized) {
            let line = position.precedingLines + 1
            if try consume(pending, oversized, line) {
                position = .init(byteOffset: start.byteOffset + bytesRead, precedingLines: line)
            }
        }
        try checkCancellation(shouldCancel)
        return (position, bytesRead)
    }

    private static func checkCancellation(_ shouldCancel: @Sendable () -> Bool) throws {
        if shouldCancel() || Task<Never, Never>.isCancelled { throw CancellationError() }
    }

    private struct Stamp: Comparable {
        let seconds: Int64
        let nanoseconds: Int32

        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.seconds == rhs.seconds ? lhs.nanoseconds < rhs.nanoseconds : lhs.seconds < rhs.seconds
        }

        var approximate: Double { Double(seconds) + Double(nanoseconds) / 1_000_000_000 }
        var exact: Decimal { Decimal(seconds) + Decimal(nanoseconds) / 1_000_000_000 }
        func elapsed(since origin: Stamp) -> Double {
            Double(seconds - origin.seconds) + Double(nanoseconds - origin.nanoseconds) / 1_000_000_000
        }

        init?(_ text: Substring) {
            let parts = text.split(separator: ".", omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count), !parts[0].isEmpty,
                  parts[0].utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                  let seconds = Int64(parts[0]), seconds >= 0 else { return nil }
            var nanos: Int32 = 0
            if parts.count == 2 {
                let digits = Array(parts[1].utf8)
                guard !digits.isEmpty, digits.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                      digits.dropFirst(9).allSatisfy({ $0 == 48 }) else { return nil }
                for digit in digits.prefix(9) { nanos = nanos * 10 + Int32(digit - 48) }
                for _ in min(digits.count, 9)..<9 { nanos *= 10 }
            }
            self.seconds = seconds; self.nanoseconds = nanos
        }
    }

    private enum ParsedLine {
        case blank, malformed, unsupported
        case frame(CANFrame, Stamp, String)
    }

    private static func parse(_ bytes: [UInt8]) -> ParsedLine {
        guard let line = String(bytes: bytes, encoding: .utf8) else { return .malformed }
        let columns = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" })
        if columns.isEmpty { return .blank }
        guard columns.count == 3, columns[0].first == "(", columns[0].last == ")" else { return .malformed }
        let timestamp = columns[0].dropFirst().dropLast()
        guard let stamp = Stamp(timestamp), columns[1].utf8.count <= 64,
              columns[1].utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || [45, 46, 47, 58, 95].contains($0) }),
              let hash = columns[2].firstIndex(of: "#") else { return .malformed }
        let idText = columns[2][..<hash]
        guard idText.count == 3 || idText.count == 8,
              idText.utf8.allSatisfy({ hex($0) != nil }), let id = UInt32(idText, radix: 16) else { return .malformed }
        let extended = idText.count == 8
        guard id <= (extended ? 0x1FFFFFFF : 0x7FF) else { return .malformed }
        let payload = columns[2][columns[2].index(after: hash)...]
        // CAN FD and remote frames need different semantics; do not silently decode them as data.
        if payload.first == "#" || payload.first == "R" || payload.first == "r" { return .unsupported }
        let digits = Array(payload.utf8)
        guard digits.count <= 16, digits.count % 2 == 0 else { return .malformed }
        var data = [UInt8]()
        data.reserveCapacity(digits.count / 2)
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let high = hex(digits[index]), let low = hex(digits[index + 1]) else { return .malformed }
            data.append(high * 16 + low)
        }
        return .frame(CANFrame(interface: String(columns[1]), messageID: id, isExtended: extended, payload: data),
                      stamp, String(timestamp))
    }

    private static func hex(_ digit: UInt8) -> UInt8? {
        switch digit {
        case 48...57: return digit - 48
        case 65...70: return digit - 55
        case 97...102: return digit - 87
        default: return nil
        }
    }

    private struct RawObservation {
        let stamp: Stamp
        let timestampText: String
        let sourceLine: Int
        let rawBits: UInt64
        let rawValue: Double
        let value: Double
        let enumLabel: String?
        let isOutsideDeclaredRange: Bool
    }

    private struct SeriesMetadata {
        let frame: CANFrame
        let messageName: String
        let signal: CANSignalDefinition
    }

    private struct Builder {
        let profile: CANProfile
        let limits: CANImportLimits
        let decoder: CANDecoder
        let revisionKey: String
        var statistics = CANImportStatistics()
        var truncationReasons = [CANImportLimit]()
        var inventory = [String: CANInventoryEntry]()
        var metadata = [String: SeriesMetadata]()
        var observations = [String: [RawObservation]]()
        var minimumStamp: Stamp?
        var maximumStamp: Stamp?
        var previousStamp: Stamp?
        var stopped: Bool { !truncationReasons.isEmpty }

        init(profile: CANProfile, limits: CANImportLimits) throws {
            self.profile = profile; self.limits = limits; self.decoder = try CANDecoder(profile: profile)
            let revisions = Set(profile.provenance.map(\.revision)).sorted().joined(separator: "+")
            revisionKey = profile.id + "@" + (revisions.isEmpty ? "unversioned" : revisions)
        }

        mutating func consumeLine(_ bytes: [UInt8], oversized: Bool, sourceLine: Int) {
            statistics.linesRead += 1
            if oversized { statistics.malformedLines += 1; return }
            switch CANLogImporter.parse(bytes) {
            case .blank: return
            case .malformed: statistics.malformedLines += 1
            case .unsupported: statistics.unsupportedFrames += 1
            case .frame(let frame, let stamp, let text): admit(frame, stamp: stamp, text: text, sourceLine: sourceLine)
            }
        }

        mutating func admit(_ frame: CANFrame, stamp: Stamp, text: String, sourceLine: Int) {
            if statistics.framesRead >= limits.maximumFrames { truncationReasons.append(.frameLimit); return }
            let frameKey = frame.interface + "|" + (frame.isExtended ? "extended:" : "standard:") + String(frame.messageID, radix: 16)
            let inventoryKey = frameKey + "|" + String(frame.payload.count)
            if inventory[inventoryKey] == nil && inventory.count >= limits.maximumInventoryEntries {
                truncationReasons.append(.inventoryLimit); return
            }
            let result = decoder.decode(frame)
            let values: [CANDecodedSignal]
            if case .decoded(_, let decoded) = result { values = decoded } else { values = [] }
            let keys = values.map { revisionKey + "|" + frameKey + "|" + $0.definition.name }
            let newSeriesCount = keys.reduce(0) { $0 + (metadata[$1] == nil ? 1 : 0) }
            if newSeriesCount > limits.maximumSeries - metadata.count {
                truncationReasons.append(.seriesLimit); return
            }
            if values.count > limits.maximumObservations - statistics.observations {
                truncationReasons.append(.observationLimit); return
            }

            // Commit a complete frame only after all budgets pass. Never retain half of a multi-signal frame.
            statistics.framesRead += 1
            if let previousStamp, stamp < previousStamp { statistics.timestampReversals += 1 }
            previousStamp = stamp
            if minimumStamp == nil || stamp < minimumStamp! { minimumStamp = stamp }
            if maximumStamp == nil || stamp > maximumStamp! { maximumStamp = stamp }
            let definition = decoder.definition(for: frame)
            if inventory[inventoryKey] == nil {
                inventory[inventoryKey] = CANInventoryEntry(id: inventoryKey, interface: frame.interface,
                    messageID: frame.messageID, isExtended: frame.isExtended, actualDLC: frame.payload.count,
                    expectedDLC: definition?.dlc, shortDLC: definition?.shortDLC, messageName: definition?.name,
                    count: 0, examplePayloads: [])
            }
            inventory[inventoryKey]!.count += 1
            if inventory[inventoryKey]!.examplePayloads.count < limits.maximumExamplesPerEntry {
                let payloadHex = frame.payload.map { String(format: "%02X", $0) }.joined()
                if !inventory[inventoryKey]!.examplePayloads.contains(payloadHex) {
                    inventory[inventoryKey]!.examplePayloads.append(payloadHex)
                }
            }
            switch result {
            case .unknownMessage: statistics.unknownIDFrames += 1
            case .lengthMismatch: statistics.dlcMismatchFrames += 1
            case .decoded(let message, _):
                statistics.decodedFrames += 1
                statistics.observations += values.count
                for (key, value) in zip(keys, values) {
                    if metadata[key] == nil {
                        metadata[key] = SeriesMetadata(frame: frame, messageName: message.name, signal: value.definition)
                    }
                    if value.isOutsideDeclaredRange { statistics.outOfRangeObservations += 1 }
                    observations[key, default: []].append(RawObservation(stamp: stamp, timestampText: text,
                        sourceLine: sourceLine, rawBits: value.rawBits, rawValue: value.rawValue,
                        value: value.value, enumLabel: value.enumLabel,
                        isOutsideDeclaredRange: value.isOutsideDeclaredRange))
                }
            }
        }

        mutating func finish(sourceName: String, startAt start: CANLogPosition, endAt end: CANLogPosition,
                             shouldCancel: @Sendable () -> Bool) throws -> CANRecording {
            var series = [CANSignalSeries]()
            if let origin = minimumStamp {
                for key in metadata.keys.sorted() {
                    try CANLogImporter.checkCancellation(shouldCancel)
                    let info = metadata[key]!
                    // Reversals remain reported; sorting is only for time-based lookup. Equal timestamps retain line order.
                    var raw = observations.removeValue(forKey: key) ?? []
                    if statistics.timestampReversals > 0 {
                        raw.sort { $0.stamp == $1.stamp ? $0.sourceLine < $1.sourceLine : $0.stamp < $1.stamp }
                    }
                    var points = [CANObservation]()
                    points.reserveCapacity(raw.count)
                    for (index, value) in raw.enumerated() {
                        if index % 4096 == 0 { try CANLogImporter.checkCancellation(shouldCancel) }
                        points.append(CANObservation(time: value.stamp.elapsed(since: origin),
                            timestamp: value.stamp.approximate, timestampText: value.timestampText,
                            sourceLine: value.sourceLine, rawBits: value.rawBits, rawValue: value.rawValue,
                            value: value.value, enumLabel: value.enumLabel,
                            isOutsideDeclaredRange: value.isOutsideDeclaredRange))
                    }
                    series.append(CANSignalSeries(id: key, interface: info.frame.interface,
                        messageID: info.frame.messageID, isExtended: info.frame.isExtended,
                        messageName: info.messageName, signal: info.signal, points: points))
                }
            }
            return CANRecording(sourceName: sourceName, profile: profile,
                startTimestamp: minimumStamp?.approximate, endTimestamp: maximumStamp?.approximate,
                exactTimeBounds: minimumStamp.flatMap { start in maximumStamp.map { start.exact...$0.exact } },
                duration: minimumStamp.flatMap { start in maximumStamp.map { $0.elapsed(since: start) } } ?? 0,
                series: series, inventory: inventory.values.sorted { $0.id < $1.id },
                statistics: statistics, truncationReasons: truncationReasons, startPosition: start, endPosition: end)
        }
    }
}
