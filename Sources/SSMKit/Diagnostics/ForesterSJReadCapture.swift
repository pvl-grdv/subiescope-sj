import Foundation

/// A single, supervised pass over curated factory readings and simultaneous raw CAN.
public enum ForesterSJReadCapture {
    public struct Result: Codable, Sendable {
        public let family: String
        public let title: String
        public let did: UInt16?
        public let status: String
        public let text: String
        public let reply: DiagnosticReply?
    }

    public final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        public init() {}

        public func cancel() {
            lock.lock(); defer { lock.unlock() }
            cancelled = true
        }

        func check() throws {
            lock.lock(); defer { lock.unlock() }
            if cancelled { throw CancellationError() }
        }
    }

    /// Call on the session's serial diagnostic queue. The caller owns the capture
    /// lifecycle and may use an independent dashboard receive loop on the same transport.
    public static func run(sets: [ForesterSJReadSet], client: DiagnosticOBDClient, capture: OpenPortMixedCapture,
                           matchesVIN: (String) -> Bool, knownVIN: String? = nil, cancellation: Cancellation,
                           report: (Result) -> Void = { _ in }) throws {
        guard let transport = client.transport as? J2534DiagnosticTransport,
              transport.ownsMixedCapture(capture), client.endpoint == .engine else {
            throw DiagnosticTransportError.unavailable("An active Forester OpenPort CAN recording is required.")
        }
        guard !sets.isEmpty, Set(sets.map(\.id)).count == sets.count else {
            throw DiagnosticTransportError.invalidRequest("Choose at least one module with no duplicate selections.")
        }

        let start = ProcessInfo.processInfo.systemUptime
        var supply = SSM4SupplyMonitor(activity: "Module recording")

        func wheels() throws -> OpenPortMixedCapture.WheelState {
            try cancellation.check()
            guard transport.ownsMixedCapture(capture) else { throw DiagnosticTransportError.disconnected }
            let state = capture.wheelState(since: start, now: ProcessInfo.processInfo.systemUptime)
            switch state {
            case .closed: throw DiagnosticTransportError.disconnected
            case .moving: throw DiagnosticTransportError.unavailable("Wheel movement detected. Module recording stopped.")
            case .stationary, .unavailable: return state
            }
        }

        func confirmParked() throws {
            let deadline = ProcessInfo.processInfo.systemUptime + 1
            repeat {
                _ = try wheels()
                _ = try transport.readDashboardCAN()
                if try wheels() == .stationary { return }
                Thread.sleep(forTimeInterval: 0.01)
            } while ProcessInfo.processInfo.systemUptime < deadline
            throw DiagnosticTransportError.unavailable("No fresh stationary wheel-speed frame. Module recording stopped.")
        }

        func beforeSend() throws {
            _ = try wheels()
            try supply.check(client.identificationVoltage())
            try confirmParked()
            try cancellation.check()
        }

        func emit(_ set: ForesterSJReadSet, title: String, did: UInt16? = nil,
                  status: String, text: String, reply: DiagnosticReply? = nil) throws {
            let result = Result(family: set.family, title: title, did: did, status: status, text: text, reply: reply)
            // Deliver the status even if the native transport already finalized
            // the journal on a driver error. A write failure stops further reads.
            report(result)
            try capture.recordReadSetResult(result, endpoint: set.target.endpoint)
        }

        try cancellation.check()
        try capture.mark("Module read sets: \(sets.map(\.family).joined(separator: ", "))")
        do {
            try confirmParked()
            guard let vin = try knownVIN ?? client.readVIN(beforeSend: beforeSend), matchesVIN(vin) else {
                throw DiagnosticTransportError.unavailable("The vehicle VIN did not match the local Forester MY2017 profile.")
            }
            for set in sets {
                let identity = try client.identifySSM4(set.target, beforeSend: beforeSend)
                guard let bytes = set.identifiedECU(from: identity) else {
                    try emit(set, title: set.title, status: "skipped", text: identityMessage(identity))
                    continue
                }
                try emit(set, title: set.title, status: "identified", text: "SSMID \(hex(bytes))")
                for read in set.reads {
                    let request = read.definition.request
                    guard request.count == 3, request[0] == 0x22, read.endpoint == set.target.endpoint else {
                        throw DiagnosticTransportError.invalidRequest("The prepared read is outside the selected module route.")
                    }
                    let did = UInt16(request[1]) << 8 | UInt16(request[2])
                    let reply = try client.request(request, endpoint: set.target.endpoint, timeout: 1, beforeSend: beforeSend)
                    let status: String
                    let detail: String
                    do {
                        let signals = try read.decodeSignals(reply)
                        status = "read"
                        detail = zip(read.definition.signals, signals).map { definition, signal in
                            "\(definition.name): \(description(signal))"
                        }.joined(separator: " · ")
                    } catch DiagnosticTransportError.negativeResponse(_, let code) where [0x11, 0x12, 0x31].contains(code) {
                        status = "unsupported"
                        detail = String(format: "ECU rejected the reading (NRC %02X).", code)
                    } catch {
                        try emit(set, title: read.definition.name, did: did,
                                 status: "fault", text: error.localizedDescription, reply: reply)
                        throw error
                    }
                    try emit(set, title: read.definition.name, did: did, status: status, text: detail, reply: reply)
                }
            }
            try confirmParked()
            try cancellation.check()
            try capture.mark("Module read sets finished")
        } catch {
            try? capture.mark("Module read sets stopped: \(error.localizedDescription)")
            throw error
        }
    }

    private static func identityMessage(_ identity: SSM4IdentificationResult) -> String {
        switch identity {
        case .noReply: return "The module did not reply to SSM4 identification."
        case .rejected(let code): return String(format: "SSM4 identification rejected (NRC %02X).", code)
        case .identified(let bytes, _): return "SSMID \(hex(bytes)) did not resolve to the selected module."
        }
    }

    private static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    private static func description(_ signal: DiagnosticDecodedSignal) -> String {
        if let label = signal.enumerationLabel { return label }
        guard let value = signal.value else { return "Unavailable" }
        if signal.unit == "scalar" { return value.formatted() }
        return "\(value.formatted()) \(signal.unit)"
    }
}
