import Foundation

/// A versioned event alongside the raw candump log. Adapter time is unwrapped
/// separately from host uptime. A clock event relates those clocks to a raw frame line.
public struct OpenPortCaptureEvent: Codable, Sendable {
    public var schemaVersion = 1
    public let kind: String
    public let uptimeMicroseconds: UInt64
    public var timestampSource: String = "hostMonotonic"
    public var adapterTimestampMicroseconds: UInt32?
    public var adapterTimeMicroseconds: UInt64?
    public var frameLine: Int?
    public var requestID: UInt64?
    public var txID: UInt32?
    public var rxID: UInt32?
    public var payload: [UInt8]?
    public var text: String?
    public var utc: String?
    public var ecuFamily: String?
    public var diagnosticIdentifier: UInt16?
    public var readSetStatus: String?
    public var readSetTitle: String?
}

/// Writes each received batch directly to a new pair of companion files so the
/// usable prefix survives a helper fault or an interrupted application process.
public final class OpenPortMixedCapture: @unchecked Sendable {
    public static let comparisonIDs: Set<UInt32> = [0x0D3, 0x0D4, 0x150, 0x362, 0x368]
    public let framesURL: URL
    public let eventsURL: URL
    public let startedAt: Date
    public let startUptime: TimeInterval

    private let lock = NSLock()
    private let frames: FileHandle
    private let events: FileHandle
    private let encoder = JSONEncoder()
    private var closed = false
    private var frameCount = 0
    private var latestAdapterTime: UInt64?
    private var latestWheels: CANFrame?
    private var lastWheelMotion: TimeInterval?

    enum WheelState: Equatable {
        case closed, unavailable, moving, stationary
    }

    func wheelState(since start: TimeInterval, now: TimeInterval) -> WheelState {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return .closed }
        if let lastWheelMotion, lastWheelMotion >= start { return .moving }
        guard let frame = latestWheels, frame.payload.count == 8, let time = frame.receivedUptime,
              time >= start, (0...ForesterCANDashboard.maximumAge).contains(now - time) else { return .unavailable }
        return .stationary
    }

    package static func hostUptimeMicroseconds(_ uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> UInt64 {
        UInt64(uptime * 1_000_000)
    }

    init(baseURL: URL) throws {
        framesURL = baseURL.appendingPathExtension("can.log")
        eventsURL = baseURL.appendingPathExtension("events.jsonl")
        let fm = FileManager.default
        try fm.createDirectory(at: baseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        frames = try Self.create(framesURL)
        do {
            events = try Self.create(eventsURL)
        } catch {
            try? frames.close()
            try? fm.removeItem(at: framesURL)
            throw error
        }
        startedAt = Date()
        startUptime = ProcessInfo.processInfo.systemUptime
        var event = OpenPortCaptureEvent(kind: "started", uptimeMicroseconds: Self.hostUptimeMicroseconds(startUptime))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        event.utc = formatter.string(from: startedAt)
        do { try write(event) }
        catch {
            try? frames.close()
            try? events.close()
            try? fm.removeItem(at: framesURL)
            try? fm.removeItem(at: eventsURL)
            throw error
        }
    }

    private static func create(_ url: URL) throws -> FileHandle {
        let fm = FileManager.default
        try Data().write(to: url, options: .withoutOverwriting)
        do {
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return try FileHandle(forWritingTo: url)
        }
        catch {
            try? fm.removeItem(at: url)
            throw error
        }
    }

    public func mark(_ text: String) throws {
        let name = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(256))
        guard !name.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        guard !closed else { throw DiagnosticTransportError.disconnected }
        var event = OpenPortCaptureEvent(kind: "marker", uptimeMicroseconds: Self.hostUptimeMicroseconds())
        event.text = name
        try write(event)
    }

    func appendBatch(_ batch: [CANFrame], timestamps: [UInt32]) throws {
        lock.lock(); defer { lock.unlock() }
        guard !closed, let last = batch.last, let tick = timestamps.last, let uptime = last.receivedUptime else { return }
        var text = ""
        var frameTime: UInt64 = 0
        for (frame, tick) in zip(batch, timestamps) {
            if !frame.isExtended, frame.messageID == ForesterCANDashboard.wheelsID,
               let received = frame.receivedUptime {
                if received >= (latestWheels?.receivedUptime ?? 0) { latestWheels = frame }
                if frame.payload.count == 8, frame.payload.contains(where: { $0 != 0 }) {
                    lastWheelMotion = max(lastWheelMotion ?? 0, received)
                }
            }
            // Start with an extra epoch to leave room for a slightly older frame
            // arriving after the first observation. Original ticks remain the low 32 bits.
            frameTime = expand(tick) ?? (UInt64(UInt32.max) + 1 + UInt64(tick))
            latestAdapterTime = max(latestAdapterTime ?? 0, frameTime)
            let id = String(format: frame.isExtended ? "%08X" : "%03X", frame.messageID)
            let payload = frame.payload.map { String(format: "%02X", $0) }.joined()
            let fraction = String(format: "%06u", UInt32(frameTime % 1_000_000))
            text += "(\(frameTime / 1_000_000).\(fraction)) \(frame.interface) \(id)#\(payload)\n"
        }
        try frames.write(contentsOf: Data(text.utf8))
        frameCount += batch.count
        var event = OpenPortCaptureEvent(kind: "clock", uptimeMicroseconds: Self.hostUptimeMicroseconds(uptime))
        event.timestampSource = "adapterMappedToHostMonotonic"
        event.adapterTimestampMicroseconds = tick
        event.adapterTimeMicroseconds = frameTime
        event.frameLine = frameCount
        try write(event)
    }

    func recordReadSetResult(_ result: ForesterSJReadCapture.Result, endpoint: DiagnosticEndpoint) throws {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { throw DiagnosticTransportError.disconnected }
        var event = OpenPortCaptureEvent(kind: "read-set-result", uptimeMicroseconds: Self.hostUptimeMicroseconds())
        event.ecuFamily = result.family
        event.diagnosticIdentifier = result.did
        event.readSetStatus = result.status
        event.readSetTitle = result.title
        event.txID = endpoint.requestID
        event.rxID = endpoint.responseID
        event.text = result.text
        event.payload = result.reply?.payload
        if let timestamp = result.reply?.adapterTimestampMicroseconds {
            let tick = UInt32(truncatingIfNeeded: timestamp)
            event.adapterTimestampMicroseconds = tick
            event.adapterTimeMicroseconds = expand(tick)
        }
        try write(event)
    }

    func diagnostic(_ kind: String, id: UInt64, endpoint: DiagnosticEndpoint, payload: [UInt8]? = nil,
                    uptime: UInt64?, timestamp: UInt64? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        var event = OpenPortCaptureEvent(kind: kind, uptimeMicroseconds: uptime ?? Self.hostUptimeMicroseconds())
        event.timestampSource = uptime == nil ? "hostMonotonic" : "helperHostMonotonic"
        event.requestID = id
        event.txID = endpoint.requestID
        event.rxID = endpoint.responseID
        event.payload = payload
        if let timestamp {
            let tick = UInt32(truncatingIfNeeded: timestamp)
            event.adapterTimestampMicroseconds = tick
            event.adapterTimeMicroseconds = expand(tick)
        }
        try write(event)
    }

    func finish(fault: String? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        defer {
            try? frames.close()
            try? events.close()
        }
        try frames.synchronize()
        var event = OpenPortCaptureEvent(kind: fault == nil ? "stopped" : "fault",
                                         uptimeMicroseconds: Self.hostUptimeMicroseconds())
        event.text = fault
        try write(event)
        try events.synchronize()
    }

    private func expand(_ tick: UInt32) -> UInt64? {
        guard let latestAdapterTime else { return nil }
        let previous = UInt32(truncatingIfNeeded: latestAdapterTime)
        let offset = Int64(Int32(bitPattern: tick &- previous))
        return UInt64(Int64(latestAdapterTime) + offset)
    }

    private func write(_ event: OpenPortCaptureEvent) throws {
        var line = try encoder.encode(event)
        line.append(0x0A)
        try events.write(contentsOf: line)
    }
}
