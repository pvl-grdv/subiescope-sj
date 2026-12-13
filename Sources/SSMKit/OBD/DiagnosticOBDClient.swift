import Foundation

/// Standard OBD services over complete native diagnostic packets. The owning
/// session calls this client on its serial I/O queue. No ELM commands, bitrate
/// search, automatic DID scan, retry, reset or reconnect are performed here.
/// Other diagnostic services remain available through `request` without an OBD
/// service whitelist; procedure authorization belongs to the caller.
public final class DiagnosticOBDClient: OBDClient {
    public let transport: any DiagnosticTransport
    public let endpoint: DiagnosticEndpoint
    public let minimumRequestInterval: TimeInterval
    public var traffic: ((ELMTrafficDirection, String) -> Void)?
    public var requestTimeout: TimeInterval = 2
    public private(set) var version = ""
    public private(set) var lastMeasurementTimes: [UInt8: Date] = [:]

    public var protocolName: String {
        "ISO 15765-4 (CAN \(endpoint.extendedID ? 29 : 11)/\(endpoint.baudRate / 1_000))"
    }
    public var supportsExtended: Bool { true }
    public var batchingWorks: Bool { false }
    public var aggressiveTiming: Bool { false }
    public var allowsAutomaticProbing: Bool { false }
    public var stopPollingOnFirstFault: Bool { true }
    public var averageRequestMilliseconds: Double {
        requestCount == 0 ? 0 : totalRequestTime / Double(requestCount) * 1_000
    }

    private var adapterInfo: DiagnosticAdapterInfo?
    private var supportedPIDCache: Set<UInt8> = []
    private let paceFromCompletion: Bool
    private var lastPacingAnchor: TimeInterval?
    public private(set) var requestCount = 0
    private var totalRequestTime: TimeInterval = 0
    /// Serializes packet exchange and pacing even if two callers reach the
    /// packet entry point together. Higher-level operations use the session's
    /// I/O queue, as required by the existing synchronous OBDClient interface.
    private let exchangeLock = NSLock()
    private let cancellationLock = NSLock()
    private var cancelled = false

    /// Synchronous flag only: cancellation never calls vendor code from the UI thread.
    public func cancelPendingRequests() {
        cancellationLock.lock(); cancelled = true; cancellationLock.unlock()
    }

    private func checkCancellation() throws {
        cancellationLock.lock()
        let stopped = cancelled
        cancellationLock.unlock()
        if stopped { throw CancellationError() }
    }

    public init(transport: any DiagnosticTransport, endpoint: DiagnosticEndpoint = .engine,
                minimumRequestInterval: TimeInterval = 0.2, paceFromCompletion: Bool = false) {
        self.transport = transport
        self.endpoint = endpoint
        self.minimumRequestInterval = minimumRequestInterval
        self.paceFromCompletion = paceFromCompletion
    }

    public func start() throws {
        try checkCancellation()
        try endpoint.validate()
        try validateTiming()
        if transport.isOpen, adapterInfo != nil { return }
        let info = try transport.open()
        try checkCancellation()
        adapterInfo = info
        version = info.version.isEmpty ? info.name : "\(info.name) \(info.version)"
        supportedPIDCache = []
        lastMeasurementTimes = [:]
        lastPacingAnchor = nil
        requestCount = 0
        totalRequestTime = 0
    }

    /// Closing is explicit. A failed request propagates its error and lets the
    /// owning session stop; it does not initiate another adapter operation.
    public func close() {
        transport.close()
        supportedPIDCache = []
        lastMeasurementTimes = [:]
        adapterInfo = nil
    }

    public func relaxTiming() {
        // There is no aggressive adapter timing mode to undo and no AT command.
    }

    /// The transport's startup measurement, if it supplied one. This never sends
    /// a voltage request or synthesizes a value from vehicle PID data.
    public func adapterVoltage() -> Double? { transport.isOpen ? adapterInfo?.voltage : nil }

    /// A service-neutral packet entry point. The transport owns framing and its
    /// payload-size limits. This client checks structural/routing correctness,
    /// and typed methods below validate their own positive/negative responses.
    public func request(_ payload: [UInt8], endpoint: DiagnosticEndpoint,
                        timeout: TimeInterval) throws -> DiagnosticReply {
        try request(payload, endpoint: endpoint, timeout: timeout, beforeSend: {})
    }

    func request(_ payload: [UInt8], endpoint: DiagnosticEndpoint,
                 timeout: TimeInterval, beforeSend: () throws -> Void) throws -> DiagnosticReply {
        guard let reply = try request(payload, endpoint: endpoint, timeout: timeout, beforeSend: beforeSend, exchange: {
            try transport.exchange(payload, endpoint: endpoint, timeout: timeout)
        }) else { throw DiagnosticTransportError.malformed("The diagnostic exchange returned no result.") }
        return reply
    }

    public func identificationVoltage() throws -> Double {
        try checkCancellation()
        guard let native = transport as? J2534DiagnosticTransport else {
            throw DiagnosticTransportError.unavailable("ECU identification requires native OpenPort J2534.")
        }
        return try native.identificationVoltage()
    }

    public func identifySSM4(_ target: SSM4IdentificationTarget) throws -> SSM4IdentificationResult {
        try identifySSM4(target, beforeSend: {})
    }

    func identifySSM4(_ target: SSM4IdentificationTarget, beforeSend: () throws -> Void) throws -> SSM4IdentificationResult {
        guard let native = transport as? J2534DiagnosticTransport else {
            throw DiagnosticTransportError.unavailable("ECU identification requires native OpenPort J2534.")
        }
        let endpoint = target.endpoint
        let reply = try request([0x22, 0xF1, 0x00], endpoint: endpoint, timeout: 1, beforeSend: beforeSend) {
            try native.identifySSM4(endpoint: endpoint, timeout: 1)
        }
        return try target.identify(reply: reply)
    }

    private func request(_ payload: [UInt8], endpoint: DiagnosticEndpoint, timeout: TimeInterval,
                         beforeSend: () throws -> Void, exchange: () throws -> DiagnosticReply?) throws -> DiagnosticReply? {
        guard !payload.isEmpty, timeout.isFinite, timeout > 0 else {
            throw DiagnosticTransportError.invalidRequest("A nonempty diagnostic payload and positive finite timeout are required.")
        }
        try endpoint.validate()
        try validateTiming()
        try checkCancellation()
        exchangeLock.lock()
        defer { exchangeLock.unlock() }
        try checkCancellation()
        guard transport.isOpen else { throw DiagnosticTransportError.disconnected }

        // Mixed reception can hold the helper IPC lock before a diagnostic write.
        // In that session, pace from completion so this delay cannot compress wire intervals.
        if let previous = lastPacingAnchor {
            var remaining = minimumRequestInterval - (ProcessInfo.processInfo.systemUptime - previous)
            while remaining > 0 {
                try checkCancellation()
                guard transport.isOpen else { throw DiagnosticTransportError.disconnected }
                Thread.sleep(forTimeInterval: min(remaining, 0.05))
                remaining = minimumRequestInterval - (ProcessInfo.processInfo.systemUptime - previous)
            }
        }
        try beforeSend()
        guard transport.isOpen else { throw DiagnosticTransportError.disconnected }
        try checkCancellation()
        let started = ProcessInfo.processInfo.systemUptime
        lastPacingAnchor = started
        var countAttempt = true
        defer {
            let finished = ProcessInfo.processInfo.systemUptime
            if paceFromCompletion { lastPacingAnchor = finished }
            if countAttempt {
                requestCount += 1
                totalRequestTime += max(0, finished - started)
            }
        }

        let result: DiagnosticReply?
        do {
            result = try exchange()
        } catch DiagnosticTransportError.preSendBacklog {
            countAttempt = false
            throw DiagnosticTransportError.preSendBacklog
        }
        // The helper journal records individual driver calls even on failure. Only a completed
        // exchange (including a completed identification receive window) confirms a transmission here.
        traffic?(.sent, "\(Self.hexID(endpoint.requestID)): \(Self.hex(payload))")
        guard let reply = result else { return nil }
        let containsVIN = payload.starts(with: [0x09, 0x02]) || payload.starts(with: [0x22, 0xF1, 0x90])
        traffic?(.received, containsVIN ? "(VIN reply hidden)" : "\(Self.hexID(reply.responseID)): \(Self.hex(reply.payload))")
        guard reply.responseID == endpoint.responseID else {
            throw DiagnosticTransportError.malformed("Response came from a different ECU.")
        }
        guard !reply.payload.isEmpty else { throw DiagnosticTransportError.malformed("Empty diagnostic response.") }
        return reply
    }

    private func validateTiming() throws {
        guard minimumRequestInterval.isFinite, minimumRequestInterval >= 0 else {
            throw DiagnosticTransportError.invalidRequest("The minimum request interval must be finite and nonnegative.")
        }
    }

    // MARK: Standard live values

    public func supportedPIDs() throws -> Set<UInt8> {
        supportedPIDCache = []
        var supported: Set<UInt8> = []
        var base = 0
        while base <= 0xE0 {
            let (mask, _) = try readPIDReply(UInt8(base), timeout: 6)
            supported.formUnion(OBDParameters.supportedPIDs(base: UInt8(base), mask: mask))
            guard base < 0xE0, mask[3] & 1 != 0 else { break }
            base += 0x20
        }
        supportedPIDCache = supported
        return supported
    }

    /// OBDClient's legacy fallback is nonthrowing, so native clients must not
    /// perform I/O here and hide transport faults. This returns only entries
    /// from a successfully completed supported-PID inventory.
    public func probePIDs(_ pids: [UInt8]) -> Set<UInt8> {
        Set(pids).intersection(supportedPIDCache)
    }

    public func readPID(_ pid: UInt8, timeout: TimeInterval? = nil) throws -> [UInt8] {
        lastMeasurementTimes = [:]
        let (data, time) = try readPIDReply(pid, timeout: timeout ?? requestTimeout)
        lastMeasurementTimes = [pid: time]
        return data
    }

    /// One request per distinct PID, in supplied order. All values and their
    /// individual receive timestamps belong to this call; earlier samples are
    /// never substituted. A partial failed batch is not returned as success.
    public func readPIDs(_ pids: [UInt8]) throws -> [UInt8: [UInt8]] {
        lastMeasurementTimes = [:]
        var result: [UInt8: [UInt8]] = [:]
        var times: [UInt8: Date] = [:]
        for pid in pids where result[pid] == nil {
            let (data, receivedAt) = try readPIDReply(pid, timeout: requestTimeout)
            result[pid] = data
            times[pid] = receivedAt
        }
        lastMeasurementTimes = times
        return result
    }

    private func readPIDReply(_ pid: UInt8, timeout: TimeInterval) throws -> ([UInt8], Date) {
        let reply = try request([0x01, pid], endpoint: endpoint, timeout: timeout)
        let data = try DiagnosticResponse.data(in: reply, endpoint: endpoint,
                                               requestService: 0x01, positivePrefix: [0x41, pid])
        try Self.validatePIDData(data, pid: pid)
        return (data, reply.receivedAt)
    }

    private static func validatePIDData(_ data: [UInt8], pid: UInt8, freezeFrame: Bool = false) throws {
        let expected: Int?
        if freezeFrame && pid == 0x02 { expected = 2 }
        else if pid % 0x20 == 0 { expected = 4 }
        else { expected = OBDParameters.byPID[pid]?.dataBytes }
        if let expected {
            guard data.count == expected else {
                throw DiagnosticTransportError.malformed("PID \(hex([pid])) needs exactly \(expected) data bytes; received \(data.count).")
            }
        } else if data.isEmpty {
            throw DiagnosticTransportError.malformed("The PID response has no data.")
        }
    }

    // MARK: Explicit extended reads

    public func readDIDs(header: String, response: String, dids: [UInt16]) throws -> [UInt16: [UInt8]] {
        guard !dids.isEmpty else { return [:] }
        let route = try moduleEndpoint(header: header, response: response)
        var result: [UInt16: [UInt8]] = [:]
        for did in dids where result[did] == nil { result[did] = try readDID(did, endpoint: route) }
        return result
    }

    /// Only the explicitly supplied IDs are queried, once each. No implicit
    /// support bitmap, range walk or additional module discovery is performed.
    /// Known unsupported NRCs omit an ID; all timeouts and other faults throw.
    /// `giveUpAfter` remains for OBDClient compatibility: silence is a transport
    /// timeout here and therefore terminates immediately, never after retries.
    public func probeDIDs(header: String, response: String, dids: [UInt16], giveUpAfter: Int = 8) throws -> ELM327.DIDSurvey {
        guard giveUpAfter > 0 else { throw DiagnosticTransportError.invalidRequest("giveUpAfter must be positive.") }
        guard !dids.isEmpty else { return ELM327.DIDSurvey() }
        let route = try moduleEndpoint(header: header, response: response)
        var survey = ELM327.DIDSurvey()
        var seen: Set<UInt16> = []
        for did in dids where seen.insert(did).inserted {
            do { survey.answered[did] = try readDID(did, endpoint: route) }
            catch {
                guard Self.isUnsupported(error, service: 0x22) else { throw error }
            }
        }
        return survey
    }

    private func moduleEndpoint(header: String, response: String) throws -> DiagnosticEndpoint {
        guard !header.isEmpty, !response.isEmpty, header.count <= 8, response.count <= 8,
              header.allSatisfy(\.isHexDigit), response.allSatisfy(\.isHexDigit),
              let requestID = UInt32(header, radix: 16), let responseID = UInt32(response, radix: 16) else {
            throw DiagnosticTransportError.invalidRequest("Request and response headers must be explicit hexadecimal CAN identifiers.")
        }
        let route = DiagnosticEndpoint(requestID: requestID, responseID: responseID,
                                       baudRate: endpoint.baudRate, extendedID: endpoint.extendedID)
        try route.validate()
        return route
    }

    private func readDID(_ did: UInt16, endpoint route: DiagnosticEndpoint) throws -> [UInt8] {
        let high = UInt8(did >> 8), low = UInt8(did & 0xFF)
        let reply = try request([0x22, high, low], endpoint: route, timeout: requestTimeout)
        let data = try DiagnosticResponse.data(in: reply, endpoint: route,
                                               requestService: 0x22, positivePrefix: [0x62, high, low])
        guard !data.isEmpty else { throw DiagnosticTransportError.malformed("The DID response has no data.") }
        return data
    }

    // MARK: Identification and codes

    public func readVIN() throws -> String? {
        try readVIN(beforeSend: {})
    }

    func readVIN(beforeSend: () throws -> Void) throws -> String? {
        do {
            let reply = try request([0x09, 0x02], endpoint: endpoint, timeout: 6, beforeSend: beforeSend)
            let data = try DiagnosticResponse.data(in: reply, endpoint: endpoint,
                                                   requestService: 0x09, positivePrefix: [0x49, 0x02])
            guard data.count == 18, data[0] == 1 else {
                throw DiagnosticTransportError.malformed("VIN response must contain one item and exactly 17 VIN characters.")
            }
            let vin = Array(data.dropFirst())
            guard vin.allSatisfy({ byte in
                (0x30...0x39).contains(byte) || ((0x41...0x5A).contains(byte) && ![0x49, 0x4F, 0x51].contains(byte))
            }) else { throw DiagnosticTransportError.malformed("VIN response contains invalid characters.") }
            return String(decoding: vin, as: UTF8.self)
        } catch {
            if Self.isUnsupported(error, service: 0x09) { return nil }
            throw error
        }
    }

    public func readTroubleCodes() throws -> ELM327.TroubleCodes {
        let confirmed = try codes(service: 0x03, optional: false)
        let pending = try codes(service: 0x07, optional: true)
        let permanent = try codes(service: 0x0A, optional: true)
        return ELM327.TroubleCodes(confirmed: confirmed, pending: pending, permanent: permanent)
    }

    private func codes(service: UInt8, optional: Bool) throws -> [String] {
        do {
            let reply = try request([service], endpoint: endpoint, timeout: 6)
            let data = try DiagnosticResponse.data(in: reply, endpoint: endpoint,
                                                   requestService: service, positivePrefix: [service &+ 0x40])
            guard let count = data.first else { throw DiagnosticTransportError.malformed("CAN DTC response has no count byte.") }
            let end = 1 + Int(count) * 2
            guard data.count >= end else { throw DiagnosticTransportError.malformed("CAN DTC response is shorter than its declared code count.") }
            guard data.dropFirst(end).allSatisfy({ $0 == 0 }) else {
                throw DiagnosticTransportError.malformed("CAN DTC response contains undeclared nonzero trailing bytes.")
            }
            var result: [String] = []
            for index in stride(from: 1, to: end, by: 2) {
                guard data[index] != 0 || data[index + 1] != 0 else {
                    throw DiagnosticTransportError.malformed("CAN DTC count includes an empty code.")
                }
                let code = ELM327.troubleCode(data[index], data[index + 1])
                if !result.contains(code) { result.append(code) }
            }
            return result
        } catch {
            if optional && Self.isUnsupported(error, service: service) { return [] }
            throw error
        }
    }

    /// This state-changing service is called only by an explicit caller action.
    /// It is never used during startup, discovery, error handling or shutdown.
    public func clearTroubleCodes() throws {
        let reply = try request([0x04], endpoint: endpoint, timeout: 6)
        let data = try DiagnosticResponse.data(in: reply, endpoint: endpoint,
                                               requestService: 0x04, positivePrefix: [0x44])
        guard data.isEmpty else { throw DiagnosticTransportError.malformed("Unexpected data after the clear-DTC acknowledgement.") }
    }

    // MARK: Existing freeze-frame interface

    public func answers(toOBD payload: [UInt8]) throws -> [[UInt8]] {
        guard let service = payload.first else { throw DiagnosticTransportError.invalidRequest("Empty OBD request.") }
        var prefix: [UInt8] = [service &+ 0x40]
        switch service {
        case 0x01, 0x09:
            guard payload.count == 2 else { throw DiagnosticTransportError.invalidRequest("This OBD service needs one PID.") }
            prefix.append(payload[1])
        case 0x02, 0x22:
            guard payload.count == 3 else { throw DiagnosticTransportError.invalidRequest("This OBD request needs two identifier bytes.") }
            prefix.append(contentsOf: payload.dropFirst())
        default: break
        }
        do {
            let reply = try request(payload, endpoint: endpoint, timeout: requestTimeout)
            let data = try DiagnosticResponse.data(in: reply, endpoint: endpoint,
                                                   requestService: service, positivePrefix: prefix)
            if service == 0x01 || service == 0x02 {
                try Self.validatePIDData(data, pid: payload[1], freezeFrame: service == 0x02)
            }
            return [reply.payload]
        } catch {
            if Self.isUnsupported(error, service: service) { return [] }
            throw error
        }
    }

    private static func isUnsupported(_ error: Error, service: UInt8) -> Bool {
        guard let diagnostic = error as? DiagnosticTransportError,
              case let .negativeResponse(actualService, code) = diagnostic else { return false }
        return actualService == service && [UInt8(0x11), 0x12, 0x31].contains(code)
    }

    private static func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02X", $0) }.joined(separator: " ") }
    private static func hexID(_ address: UInt32) -> String { String(address, radix: 16, uppercase: true) }
}
