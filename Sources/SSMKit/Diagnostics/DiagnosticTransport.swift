import Foundation

/// A physical diagnostic route. Addresses are explicit: a reply address is never guessed.
public struct DiagnosticEndpoint: Codable, Hashable, Sendable {
    public var requestID: UInt32
    public var responseID: UInt32
    public var baudRate: UInt32
    public var extendedID: Bool

    public init(requestID: UInt32, responseID: UInt32, baudRate: UInt32 = 500_000, extendedID: Bool = false) {
        self.requestID = requestID
        self.responseID = responseID
        self.baudRate = baudRate
        self.extendedID = extendedID
    }

    public static let engine = DiagnosticEndpoint(requestID: 0x7E0, responseID: 0x7E8)

    public func validate() throws {
        let limit: UInt32 = extendedID ? 0x1FFFFFFF : 0x7FF
        guard requestID <= limit, responseID <= limit, requestID != responseID,
              baudRate > 0, baudRate <= 1_000_000 else {
            throw DiagnosticTransportError.invalidRequest("Invalid CAN identifiers or bit rate.")
        }
    }
}

public struct DiagnosticAdapterInfo: Codable, Equatable, Sendable {
    public var name: String
    public var version: String
    public var voltage: Double?

    public init(name: String, version: String, voltage: Double? = nil) {
        self.name = name; self.version = version; self.voltage = voltage
    }
}

public struct DiagnosticReply: Codable, Equatable, Sendable {
    public var responseID: UInt32
    /// Complete reassembled diagnostic payload, including the service byte.
    public var payload: [UInt8]
    public var receivedAt: Date
    /// Adapter clock, not wall-clock time. Keep separate from receivedAt.
    public var adapterTimestampMicroseconds: UInt64?

    public init(responseID: UInt32, payload: [UInt8], receivedAt: Date = Date(), adapterTimestampMicroseconds: UInt64? = nil) {
        self.responseID = responseID; self.payload = payload; self.receivedAt = receivedAt
        self.adapterTimestampMicroseconds = adapterTimestampMicroseconds
    }
}

public enum DiagnosticTransportError: Error, LocalizedError, Equatable, Sendable {
    case invalidRequest(String)
    case unavailable(String)
    case disconnected
    /// The helper completed a bounded drain and returned before calling PassThruWriteMsgs.
    case preSendBacklog
    case timeout(String)
    case malformed(String)
    case driver(operation: String, code: Int, detail: String)
    case negativeResponse(service: UInt8, code: UInt8)

    public var errorDescription: String? {
        switch self {
        case .invalidRequest(let detail), .unavailable(let detail), .malformed(let detail): return detail
        case .disconnected: return "The diagnostic connection is closed. Connect again when ready."
        case .preSendBacklog:
            if Locale.current.language.languageCode?.identifier == "ru" {
                return "Очередь приёма J2534 оставалась занята. Запрос к ЭБУ не отправлен."
            }
            return "The J2534 receive queue remained busy. The request was not sent to the ECU."
        case .timeout(let operation): return "Timed out during \(operation). The connection was stopped; no automatic retry was sent."
        case .driver(let operation, let code, let detail): return "\(operation) failed (\(code)): \(detail)"
        case .negativeResponse(let service, let code): return String(format: "ECU rejected service %02X (response code %02X).", service, code)
        }
    }
}

/// Complete diagnostic packets, independent of ELM commands, OBD modes or Subaru services.
/// A transport must serialize requests and enforce its timeout even when a native driver stalls.
/// Session/procedure policy belongs above this interface; no service-ID whitelist is imposed here.
public protocol DiagnosticTransport: AnyObject, Sendable {
    var isOpen: Bool { get }
    func open() throws -> DiagnosticAdapterInfo
    func exchange(_ payload: [UInt8], endpoint: DiagnosticEndpoint, timeout: TimeInterval) throws -> DiagnosticReply
    func close()
}

/// Standard diagnostic response validation shared by typed service implementations.
public enum DiagnosticResponse {
    public static func data(in reply: DiagnosticReply, endpoint: DiagnosticEndpoint,
                            requestService: UInt8, positivePrefix: [UInt8]) throws -> [UInt8] {
        guard reply.responseID == endpoint.responseID else {
            throw DiagnosticTransportError.malformed("Response came from a different ECU.")
        }
        if reply.payload.first == 0x7F {
            guard reply.payload.count == 3, reply.payload[1] == requestService else {
                throw DiagnosticTransportError.malformed("Malformed or unrelated negative response.")
            }
            throw DiagnosticTransportError.negativeResponse(service: requestService, code: reply.payload[2])
        }
        guard !positivePrefix.isEmpty, reply.payload.starts(with: positivePrefix) else {
            throw DiagnosticTransportError.malformed("Response service or identifier did not match the request.")
        }
        return Array(reply.payload.dropFirst(positivePrefix.count))
    }
}
