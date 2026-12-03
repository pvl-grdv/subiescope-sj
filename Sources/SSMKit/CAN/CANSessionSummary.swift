import Foundation

/// Offline inspection of the original frame log and event journal from one recording.
public struct CANSessionSummary: Encodable, Equatable {
    public enum State: String, Encodable {
        case complete, faulted, unterminated
    }

    public enum LoadError: Error, Equatable, LocalizedError {
        case invalidFilename
        case invalidEvent(line: Int)
        case unsupportedVersion(Int)

        public var errorDescription: String? {
            switch self {
            case .invalidFilename: return "Choose a .can.log or .events.jsonl file from a CAN recording session."
            case .invalidEvent(let line): return "Invalid CAN session event on line \(line)."
            case .unsupportedVersion(let version): return "Unsupported CAN session event format \(version)."
            }
        }
    }

    public let name: String
    /// `nil` indicates a missing companion frame file. Zero describes an existing empty capture.
    public let frameCount: Int?
    public let eventCounts: [String: Int]
    public let state: State
    public let incompleteLastEvent: Bool

    public struct Event: Identifiable, Sendable {
        public let id: Int
        public let kind: String
        public let elapsedHostMicroseconds: Double?
        public let adapterTimeMicroseconds: UInt64?
        public let estimatedAdapterTime: Bool
        public let txID: UInt32?
        public let rxID: UInt32?
        public let payload: [UInt8]?
        public let text: String?
    }

    public struct EventPage: Sendable {
        public let events: [Event]
        public let hasNext: Bool
        public let incompleteLastEvent: Bool
    }

    private struct JournalEvent: Decodable {
        let schemaVersion: Int
        let kind: String
        let uptimeMicroseconds: UInt64?
        let adapterTimeMicroseconds: UInt64?
        let txID: UInt32?
        let rxID: UInt32?
        let payload: [UInt8]?
        let text: String?
    }

    public static func load(from url: URL) throws -> Self {
        guard let session = sessionBase(from: url) else { throw LoadError.invalidFilename }
        var events: [String: Int] = [:]
        let incomplete = try readJournal(session.appendingPathExtension("events.jsonl")) { event, _ in
            events[event.kind, default: 0] += 1
            return true
        }
        let capture = session.appendingPathExtension("can.log")
        let frameCount: Int?
        if FileManager.default.fileExists(atPath: capture.path) {
            var count = 0
            try CANLogImporter.forEachRawFrame(from: capture) { _ in count += 1 }
            frameCount = count
        } else {
            frameCount = nil
        }
        let state: State
        if events["fault"] != nil { state = .faulted }
        else if events["stopped"] != nil && !incomplete { state = .complete }
        else { state = .unterminated }
        return Self(name: session.lastPathComponent, frameCount: frameCount, eventCounts: events,
                    state: state, incompleteLastEvent: incomplete)
    }

    public static func companionJournal(for capture: URL) -> URL? {
        guard capture.lastPathComponent.hasSuffix(".can.log"), let session = sessionBase(from: capture) else { return nil }
        let journal = session.appendingPathExtension("events.jsonl")
        return FileManager.default.fileExists(atPath: journal.path) ? journal : nil
    }

    public static func eventPage(from url: URL, offset: Int, limit: Int = 250) throws -> EventPage {
        guard let session = sessionBase(from: url) else { throw LoadError.invalidFilename }
        guard offset >= 0, (1...500).contains(limit) else { throw CANImportError.invalidLimits }
        var events: [Event] = []
        var hostStart: UInt64?
        var lastAnchor: (host: UInt64, adapter: UInt64)?
        var skipped = 0
        var hasNext = false
        let incomplete = try readJournal(session.appendingPathExtension("events.jsonl")) { event, line in
            if hostStart == nil { hostStart = event.uptimeMicroseconds }
            if event.kind == "clock" {
                if let host = event.uptimeMicroseconds, let adapter = event.adapterTimeMicroseconds {
                    lastAnchor = (host, adapter)
                }
                return true
            }
            if skipped < offset { skipped += 1; return true }
            guard events.count < limit else { hasNext = true; return false }
            let elapsed = hostStart.flatMap { start in event.uptimeMicroseconds.map { Double($0) - Double(start) } }
            var adapter = event.adapterTimeMicroseconds
            var estimated = false
            if adapter == nil, let anchor = lastAnchor, let host = event.uptimeMicroseconds {
                let difference = Double(host) - Double(anchor.host)
                // A host timestamp can be aligned using a nearby observed clock pair.
                // A distant pair cannot establish when a pause or disconnect occurred on the bus.
                if abs(difference) <= 2_000_000 {
                    adapter = UInt64(exactly: Double(anchor.adapter) + difference)
                    estimated = adapter != nil
                }
            }
            events.append(Event(id: line, kind: event.kind, elapsedHostMicroseconds: elapsed,
                                adapterTimeMicroseconds: adapter, estimatedAdapterTime: estimated,
                                txID: event.txID, rxID: event.rxID, payload: event.payload, text: event.text))
            return true
        }
        return EventPage(events: events, hasNext: hasNext, incompleteLastEvent: incomplete)
    }

    private static func sessionBase(from url: URL) -> URL? {
        let filename = url.lastPathComponent
        guard url.isFileURL,
              let suffix = [".events.jsonl", ".can.log"].first(where: { filename.hasSuffix($0) }),
              filename.count > suffix.count else { return nil }
        return url.deletingLastPathComponent().appendingPathComponent(String(filename.dropLast(suffix.count)))
    }

    private static func readJournal(_ url: URL, visit: (JournalEvent, Int) -> Bool) throws -> Bool {
        let journal = url.resolvingSymlinksInPath()
        guard try journal.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw LoadError.invalidFilename
        }
        let handle = try FileHandle(forReadingFrom: journal)
        defer { try? handle.close() }
        let maximumEventBytes = 64 * 1024
        let decoder = JSONDecoder()
        var line = 0

        func consume(_ data: Data) throws -> Bool {
            guard data.count <= maximumEventBytes else { throw LoadError.invalidEvent(line: line) }
            if data.allSatisfy({ $0 == 9 || $0 == 13 || $0 == 32 }) { return true }
            let event = try decoder.decode(JournalEvent.self, from: data)
            guard event.schemaVersion == 1 else { throw LoadError.unsupportedVersion(event.schemaVersion) }
            guard !event.kind.isEmpty else { throw LoadError.invalidEvent(line: line) }
            return visit(event, line)
        }

        var pending = Data()
        while let chunk = try handle.read(upToCount: maximumEventBytes), !chunk.isEmpty {
            try Task.checkCancellation()
            pending.append(chunk)
            var start = pending.startIndex
            while let newline = pending[start...].firstIndex(of: 10) {
                line += 1
                do { if try !consume(pending[start..<newline]) { return false } }
                catch is DecodingError { throw LoadError.invalidEvent(line: line) }
                start = pending.index(after: newline)
            }
            pending.removeSubrange(..<start)
            guard pending.count <= maximumEventBytes else { throw LoadError.invalidEvent(line: line + 1) }
        }
        if !pending.isEmpty {
            line += 1
            do { _ = try consume(pending) }
            catch is DecodingError { return true }
        }
        return false
    }
}
