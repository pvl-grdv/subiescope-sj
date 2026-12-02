import Foundation

// Packet-layout references (UDSonCAN's published service implementation):
// https://udsoncan.readthedocs.io/en/latest/_modules/udsoncan/services/ReadDataByIdentifier.html
// https://udsoncan.readthedocs.io/en/latest/_modules/udsoncan/services/ReadDTCInformation.html

/// A UDS three-byte DTC and its unmodified status byte. The ECU's DTC format
/// is not inferred from this packet, so these are not converted to OBD P-codes.
public struct UDSTroubleCodeRecord: Equatable, Sendable {
    public let code: UInt32
    public let status: UInt8

    public init(code: UInt32, status: UInt8) {
        self.code = code
        self.status = status
    }
}

/// The full packet and adapter/receive metadata remain available for inspection.
public struct UDSTroubleCodeReport: Equatable, Sendable {
    public let reply: DiagnosticReply
    public let statusAvailabilityMask: UInt8
    public let records: [UDSTroubleCodeRecord]

    public init(reply: DiagnosticReply, statusAvailabilityMask: UInt8, records: [UDSTroubleCodeRecord]) {
        self.reply = reply
        self.statusAvailabilityMask = statusAvailabilityMask
        self.records = records
    }
}

/// ECU software information read from UDS DID F189. Retain the reply for binary values.
public struct SSM4SoftwareInformation: Sendable {
    public let reply: DiagnosticReply

    public var text: String? {
        var bytes = reply.payload.dropFirst(3)
        while bytes.last == 0 { bytes.removeLast() }
        guard !bytes.isEmpty, bytes.allSatisfy({ (0x20...0x7E).contains($0) }) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// Explicit, read-only UDS services over the session's existing packet client.
/// All calls share that client's transport, serialization, pacing, and timeout.
/// Invoke on the session's I/O queue; these methods do not open, scan, change
/// sessions, retry, clear codes, or reconnect an adapter.
public struct DiagnosticServices {
    private let client: DiagnosticOBDClient

    public init(client: DiagnosticOBDClient) { self.client = client }

    /// Service 22, one explicitly selected DID. Validate its echo and preserve
    /// all bytes. DID-specific length and scaling require a qualified definition;
    /// zero bytes are not guessed to be padding and are never trimmed here.
    public func readDID(_ did: UInt16, endpoint: DiagnosticEndpoint) throws -> DiagnosticReply {
        let high = UInt8(did >> 8), low = UInt8(did & 0xFF)
        let reply = try client.request([0x22, high, low], endpoint: endpoint, timeout: client.requestTimeout)
        let data = try DiagnosticResponse.data(in: reply, endpoint: endpoint,
                                               requestService: 0x22, positivePrefix: [0x62, high, low])
        guard !data.isEmpty else { throw DiagnosticTransportError.malformed("The DID response has no data.") }
        return reply
    }

    /// The SSM4 Software Information read. Use a route that has already been identified.
    public func readSSM4SoftwareInformation(endpoint: DiagnosticEndpoint) throws -> SSM4SoftwareInformation {
        SSM4SoftwareInformation(reply: try readDID(0xF189, endpoint: endpoint))
    }

    /// Service 19 / subfunction 02: status availability followed by exact
    /// four-byte records (three-byte code, one-byte status). Partial records,
    /// including trailing zero padding, are errors. Complete records retain
    /// their order, duplicates, and even all-zero code/status values: deciding
    /// that such a record means padding requires a qualified ECU profile.
    /// An availability byte with no records is a valid empty report.
    public func readDTCs(endpoint: DiagnosticEndpoint, statusMask: UInt8 = 0xFF) throws -> UDSTroubleCodeReport {
        let reply = try client.request([0x19, 0x02, statusMask], endpoint: endpoint, timeout: client.requestTimeout)
        return try Self.decodeDTCs(reply, endpoint: endpoint)
    }

    static func decodeDTCs(_ reply: DiagnosticReply, endpoint: DiagnosticEndpoint) throws -> UDSTroubleCodeReport {
        let data = try DiagnosticResponse.data(in: reply, endpoint: endpoint,
                                               requestService: 0x19, positivePrefix: [0x59, 0x02])
        guard let availability = data.first else {
            throw DiagnosticTransportError.malformed("The UDS DTC response has no status availability mask.")
        }
        guard (data.count - 1) % 4 == 0 else {
            throw DiagnosticTransportError.malformed("The UDS DTC response contains an incomplete four-byte record or undeclared padding.")
        }
        var records: [UDSTroubleCodeRecord] = []
        records.reserveCapacity((data.count - 1) / 4)
        for offset in stride(from: 1, to: data.count, by: 4) {
            let code = (UInt32(data[offset]) << 16) | (UInt32(data[offset + 1]) << 8) | UInt32(data[offset + 2])
            records.append(UDSTroubleCodeRecord(code: code, status: data[offset + 3]))
        }
        return UDSTroubleCodeReport(reply: reply, statusAvailabilityMask: availability, records: records)
    }
}
