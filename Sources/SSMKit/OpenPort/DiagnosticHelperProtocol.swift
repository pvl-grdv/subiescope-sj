import Foundation

/// Private, versioned, newline-delimited IPC. These are diagnostic packets, not ELM commands.
/// Kept in SSMKit so the application and its bundled helper cannot silently drift apart.
public struct DiagnosticHelperCommand: Codable, Sendable {
    public var schemaVersion = 1
    public var id: UInt64
    public var operation: String
    public var libraryPath: String?
    public var endpoint: DiagnosticEndpoint?
    public var payload: [UInt8]?
    public var timeoutMilliseconds: UInt32?
    public var captureRaw: Bool?

    public init(id: UInt64, operation: String, libraryPath: String? = nil,
                endpoint: DiagnosticEndpoint? = nil, payload: [UInt8]? = nil,
                timeoutMilliseconds: UInt32? = nil, captureRaw: Bool? = nil) {
        self.id = id
        self.operation = operation
        self.libraryPath = libraryPath
        self.endpoint = endpoint
        self.payload = payload
        self.timeoutMilliseconds = timeoutMilliseconds
        self.captureRaw = captureRaw
    }
}

public struct DiagnosticHelperEvent: Codable, Sendable {
    public var schemaVersion = 1
    public var id: UInt64
    public var kind: String
    public var operation: String?
    public var code: Int?
    public var detail: String?
    public var bytes: [UInt8]?
    public var adapterTimestampMicroseconds: UInt64?
    public var adapter: DiagnosticAdapterInfo?
    public var reply: DiagnosticReply?
    public var millivolts: UInt?
    public var frames: [CANFrame]?
    public var frameAdapterTimestamps: [UInt32]?
    public var uptimeMicroseconds: UInt64?

    public init(id: UInt64, kind: String, operation: String? = nil, code: Int? = nil,
                detail: String? = nil, bytes: [UInt8]? = nil,
                adapterTimestampMicroseconds: UInt64? = nil,
                adapter: DiagnosticAdapterInfo? = nil, reply: DiagnosticReply? = nil, millivolts: UInt? = nil,
                frames: [CANFrame]? = nil, frameAdapterTimestamps: [UInt32]? = nil,
                uptimeMicroseconds: UInt64? = nil) {
        self.id = id
        self.kind = kind
        self.operation = operation
        self.code = code
        self.detail = detail
        self.bytes = bytes
        self.adapterTimestampMicroseconds = adapterTimestampMicroseconds
        self.adapter = adapter
        self.reply = reply
        self.millivolts = millivolts
        self.frames = frames
        self.frameAdapterTimestamps = frameAdapterTimestamps
        self.uptimeMicroseconds = uptimeMicroseconds
    }
}
