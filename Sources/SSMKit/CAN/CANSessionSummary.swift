import Foundation

/// Offline inspection of the original frame log and event journal from one recording.
public struct CANSessionSummary: Encodable, Equatable {
    public enum State: String, Encodable {
        case complete, interrupted, faulted, unterminated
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
    public let faultMessage: String?
    public let readSetWarning: String?
    public let incompleteLastEvent: Bool

    public let readStatusCounts: [String: Int]
    public let readResults: [Event]?

    public struct Event: Identifiable, Sendable, Equatable, Encodable {
        public let id: Int
        public let kind: String
        public let elapsedHostMicroseconds: Double?
        public let adapterTimeMicroseconds: UInt64?
        public let estimatedAdapterTime: Bool
        public let txID: UInt32?
        public let rxID: UInt32?
        public let payload: [UInt8]?
        public let text: String?
        public let ecuFamily: String?
        public let diagnosticIdentifier: UInt16?
        public let readSetStatus: String?
        public let readSetTitle: String?

        public var diagnosticCode: String? {
            diagnosticIdentifier.map { String(format: "%04X", $0) }
        }

        public var route: String {
            [txID, rxID].compactMap { $0 }.map { String(format: "%03X", $0) }.joined(separator: " → ")
        }

        public var payloadHex: String? {
            payload?.map { String(format: "%02X", $0) }.joined(separator: " ")
        }
    }

    public enum EventFilter: Equatable, Sendable {
        case all
        case moduleResults(family: String?)
    }

    public struct EventPage: Sendable {
        public let recordingWarning: String?
        public let families: [String]
        public let readStatusCounts: [String: Int]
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
        let ecuFamily: String?
        let diagnosticIdentifier: UInt16?
        let readSetStatus: String?
        let readSetTitle: String?
    }

    // A cancelled pass can still close both files normally. The recorder's
    // start/end markers distinguish that case from a completed read set.
    private struct ModulePass {
        var warning: String?

        mutating func observe(_ event: Event) {
            guard event.kind == "marker", let text = event.text else { return }
            if text.hasPrefix("Module read sets: ") {
                warning = "The module pass has no finish marker. Results may be incomplete."
            } else if text == "Module read sets finished" {
                warning = nil
            } else if text.hasPrefix("Module read sets stopped:") {
                warning = text
            }
        }
    }

    public static func load(from url: URL, includeReadResults: Bool = false) throws -> Self {
        try load(from: url, includeReadResults: includeReadResults, frameBounds: nil)
    }

    /// A monitor import has already counted the frames. Keep the journal's own clock anchor
    /// to distinguish a late ECU reply from a companion file recorded in another session.
    static func load(from url: URL, includeReadResults: Bool, frameBounds: ClosedRange<Double>?) throws -> Self {
        guard let session = sessionBase(from: url) else { throw LoadError.invalidFilename }
        var events: [String: Int] = [:]
        var counts: [String: Int] = [:]
        var faultMessage: String?
        var pass = ModulePass()
        var hasAnchor = false
        var results: [Event]? = includeReadResults ? [] : nil
        let incomplete = try readJournal(session.appendingPathExtension("events.jsonl")) { event in
            if let frameBounds, event.kind == "clock", !event.estimatedAdapterTime,
               let stamp = event.adapterTimeMicroseconds, frameBounds.contains(Double(stamp) / 1_000_000) {
                hasAnchor = true
            }
            events[event.kind, default: 0] += 1
            pass.observe(event)
            if event.kind == "fault" { faultMessage = event.text }
            if event.kind == "read-set-result" {
                counts[event.readSetStatus ?? "unknown", default: 0] += 1
                results?.append(event)
            }
            return true
        }
        let capture = session.appendingPathExtension("can.log")
        let frameCount: Int?
        if frameBounds != nil && !hasAnchor && !counts.isEmpty {
            throw MonitorError.invalid("The module journal has no matching CAN clock. Check the companion files.")
        }
        if frameBounds == nil && FileManager.default.fileExists(atPath: capture.path) {
            var count = 0
            try CANLogImporter.forEachRawFrame(from: capture) { _ in count += 1 }
            frameCount = count
        } else {
            frameCount = nil
        }
        let state: State
        if events["fault"] != nil { state = .faulted }
        else if events["stopped"] != nil && !incomplete { state = pass.warning == nil ? .complete : .interrupted }
        else { state = .unterminated }
        return Self(name: session.lastPathComponent, frameCount: frameCount, eventCounts: events,
                    state: state, faultMessage: faultMessage, readSetWarning: pass.warning, incompleteLastEvent: incomplete,
                    readStatusCounts: counts, readResults: results)
    }

    public static func companionJournal(for capture: URL) -> URL? {
        guard capture.lastPathComponent.hasSuffix(".can.log"), let session = sessionBase(from: capture) else { return nil }
        let journal = session.appendingPathExtension("events.jsonl")
        return FileManager.default.fileExists(atPath: journal.path) ? journal : nil
    }

    public static func eventPage(from url: URL, offset: Int, limit: Int = 250,
                                 filter: EventFilter = .all) throws -> EventPage {
        guard let session = sessionBase(from: url) else { throw LoadError.invalidFilename }
        guard offset >= 0, (1...500).contains(limit) else { throw CANImportError.invalidLimits }
        var events: [Event] = []
        var warning: String?
        var pass = ModulePass()
        var stopped = false
        var families = Set<String>()
        var counts: [String: Int] = [:]
        var skipped = 0
        var hasNext = false
        let incomplete = try readJournal(session.appendingPathExtension("events.jsonl")) { event in
            if event.kind == "clock" { return true }
            if case .moduleResults(let family) = filter {
                if event.kind == "fault" { warning = event.text ?? "Recording stopped with a fault." }
                if event.kind == "stopped" { stopped = true }
                pass.observe(event)
                guard event.kind == "read-set-result" else { return true }
                if let id = event.ecuFamily { families.insert(id) }
                if let family, event.ecuFamily != family { return true }
                counts[event.readSetStatus ?? "unknown", default: 0] += 1
            }
            if skipped < offset { skipped += 1; return true }
            if events.count == limit {
                hasNext = true
                // Only the module picker and totals need the rest of the journal.
                return filter != .all
            }
            events.append(event)
            return true
        }
        warning = warning ?? pass.warning
        if filter != .all && !stopped && warning == nil && !incomplete {
            warning = "The journal has no stop event. Results may be incomplete."
        }
        return EventPage(recordingWarning: warning, families: families.sorted(), readStatusCounts: counts, events: events,
                         hasNext: hasNext, incompleteLastEvent: incomplete)
    }

    private static func sessionBase(from url: URL) -> URL? {
        let filename = url.lastPathComponent
        guard url.isFileURL,
              let suffix = [".events.jsonl", ".can.log"].first(where: { filename.hasSuffix($0) }),
              filename.count > suffix.count else { return nil }
        return url.deletingLastPathComponent().appendingPathComponent(String(filename.dropLast(suffix.count)))
    }

    private static func readJournal(_ url: URL, visit: (Event) -> Bool) throws -> Bool {
        let journal = url.resolvingSymlinksInPath()
        guard try journal.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw LoadError.invalidFilename
        }
        let handle = try FileHandle(forReadingFrom: journal)
        defer { try? handle.close() }
        let maximumEventBytes = 64 * 1024
        let decoder = JSONDecoder()
        var line = 0
        var hostStart: UInt64?
        var lastAnchor: (host: UInt64, adapter: UInt64)?

        func consume(_ data: Data) throws -> Bool {
            try Task.checkCancellation()
            guard data.count <= maximumEventBytes else { throw LoadError.invalidEvent(line: line) }
            if data.allSatisfy({ $0 == 9 || $0 == 13 || $0 == 32 }) { return true }
            let event = try decoder.decode(JournalEvent.self, from: data)
            guard event.schemaVersion == 1 else { throw LoadError.unsupportedVersion(event.schemaVersion) }
            guard !event.kind.isEmpty else { throw LoadError.invalidEvent(line: line) }
            if hostStart == nil { hostStart = event.uptimeMicroseconds }
            if event.kind == "clock", let host = event.uptimeMicroseconds, let adapter = event.adapterTimeMicroseconds {
                lastAnchor = (host, adapter)
            }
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
            return visit(Event(id: line, kind: event.kind, elapsedHostMicroseconds: elapsed,
                               adapterTimeMicroseconds: adapter, estimatedAdapterTime: estimated,
                               txID: event.txID, rxID: event.rxID, payload: event.payload, text: event.text,
                               ecuFamily: event.ecuFamily, diagnosticIdentifier: event.diagnosticIdentifier,
                               readSetStatus: event.readSetStatus, readSetTitle: event.readSetTitle))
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
