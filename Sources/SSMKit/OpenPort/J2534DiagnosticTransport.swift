import Foundation
import CJ2534

public struct J2534HelperConfiguration: Sendable {
    public var helperURL: URL
    public var libraryURL: URL
    public var journalURL: URL
    public var endpoint: DiagnosticEndpoint
    public var startupTimeout: TimeInterval
    public var helperArguments: [String]
    public var exclusiveDeviceKey: String?
    public var mixedCAN: Bool
    public var passiveCAN: Bool

    public init(helperURL: URL, libraryURL: URL, journalURL: URL,
                endpoint: DiagnosticEndpoint = .engine, startupTimeout: TimeInterval = 8,
                helperArguments: [String] = [], exclusiveDeviceKey: String? = "openport-native",
                passiveCAN: Bool = false, mixedCAN: Bool = false) {
        self.helperURL = helperURL
        self.libraryURL = libraryURL
        self.journalURL = journalURL
        self.endpoint = endpoint
        self.startupTimeout = startupTimeout
        self.helperArguments = helperArguments
        self.exclusiveDeviceKey = exclusiveDeviceKey
        self.passiveCAN = passiveCAN
        self.mixedCAN = mixedCAN
    }
}

/// One helper owns one J2534 device. No vendor code is loaded into the application process.
/// The synchronous API is intended for OBDSession's serial I/O queue, never the main actor.
public final class J2534DiagnosticTransport: DiagnosticTransport, @unchecked Sendable {
    public let configuration: J2534HelperConfiguration
    public var journalURL: URL { configuration.journalURL }

    private enum State { case idle, open, closed, faulted }
    private let lock = NSLock()
    private let stateLock = NSLock()
    private let broadcastsLock = NSLock()
    private var broadcasts: [CANFrame] = []
    private let captureLock = NSLock()
    private var activeCapture: OpenPortMixedCapture?

    private var storedState: State = .idle
    private var state: State {
        get { stateLock.lock(); defer { stateLock.unlock() }; return storedState }
        set { stateLock.lock(); defer { stateLock.unlock() }; storedState = newValue }
    }
    private var adapter: DiagnosticAdapterInfo?
    private var sequence: UInt64 = 0
    private var journal: FileHandle?
    private var inputBuffer = Data()
    private let leaseID = UUID()
    private var ownsLease = false
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    #if !os(Windows)
    private var process: Process?
    private var input: Pipe?
    private var output: Pipe?
    private var errors: Pipe?
    #endif

    public init(configuration: J2534HelperConfiguration) {
        self.configuration = configuration
    }

    /// File capture shares the existing helper process and adds no bus requests.
    /// Protect its lifetime independently of an in-flight diagnostic exchange.
    public func startMixedCapture(at baseURL: URL) throws -> OpenPortMixedCapture {
        captureLock.lock(); defer { captureLock.unlock() }
        guard configuration.mixedCAN, isOpen else { throw DiagnosticTransportError.disconnected }
        guard activeCapture == nil else {
            throw DiagnosticTransportError.invalidRequest("A mixed CAN capture is already running.")
        }
        let capture = try OpenPortMixedCapture(baseURL: baseURL)
        activeCapture = capture
        return capture
    }

    public func stopMixedCapture(fault: String? = nil) throws {
        captureLock.lock()
        let capture = activeCapture
        activeCapture = nil
        captureLock.unlock()
        try capture?.finish(fault: fault)
    }

    func ownsMixedCapture(_ capture: OpenPortMixedCapture) -> Bool {
        currentCapture === capture
    }

    private var currentCapture: OpenPortMixedCapture? {
        captureLock.lock(); defer { captureLock.unlock() }
        return activeCapture
    }

    /// App bundles contain both the helper and its relocatable driver. Command-line builds may
    /// use an explicit SUBIESCOPE_J2534_LIBRARY path; there is no silent driver download.
    public static func bundled(endpoint: DiagnosticEndpoint = .engine, passiveCAN: Bool = false,
                               mixedCAN: Bool = false) throws -> J2534DiagnosticTransport {
        #if os(macOS)
        let fm = FileManager.default
        let executableDirectory = Bundle.main.executableURL?.deletingLastPathComponent()
            ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.deletingLastPathComponent()
        let helper = executableDirectory.appendingPathComponent("subiescope-diagnostics-helper")
        guard fm.isExecutableFile(atPath: helper.path) else {
            throw DiagnosticTransportError.unavailable("The diagnostics helper is missing. Use a complete SubieScope app bundle or build all executable products.")
        }
        let bundledLibrary = Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks/libj2534.dylib")
        let explicit = ProcessInfo.processInfo.environment["SUBIESCOPE_J2534_LIBRARY"]
        let library = explicit.map { URL(fileURLWithPath: $0) } ?? bundledLibrary
        guard fm.fileExists(atPath: library.path) else {
            throw DiagnosticTransportError.unavailable("The OpenPort driver is missing. Use the packaged app or set SUBIESCOPE_J2534_LIBRARY to your native libj2534.dylib.")
        }
        let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let log = support.appendingPathComponent("SubieScope/Diagnostics", isDirectory: true)
            .appendingPathComponent("openport-\(UUID().uuidString).jsonl")
        return J2534DiagnosticTransport(configuration: .init(helperURL: helper, libraryURL: library,
                                                             journalURL: log, endpoint: endpoint, passiveCAN: passiveCAN, mixedCAN: mixedCAN))
        #else
        throw DiagnosticTransportError.unavailable("The isolated native OpenPort backend is currently packaged for macOS.")
        #endif
    }

    /// Status reads never wait for the vendor transaction lock (including from SwiftUI).
    public var isOpen: Bool { state == .open }

    public func open() throws -> DiagnosticAdapterInfo {
        lock.lock(); defer { lock.unlock() }
        if state == .open, let adapter { return adapter }
        guard state == .idle else {
            throw DiagnosticTransportError.unavailable("This adapter session has ended. Reconnect explicitly to create a new session.")
        }
        try configuration.endpoint.validate()
        if configuration.mixedCAN && (configuration.passiveCAN || configuration.endpoint.baudRate != 500_000 || configuration.endpoint.extendedID) {
            throw DiagnosticTransportError.invalidRequest("Mixed CAN requires one standard-ID, 500 kbit/s session.")
        }
        guard configuration.startupTimeout.isFinite, (0.05...30).contains(configuration.startupTimeout) else {
            throw DiagnosticTransportError.invalidRequest("Invalid helper startup timeout.")
        }
        #if os(Windows)
        throw DiagnosticTransportError.unavailable("This helper backend requires macOS or a POSIX test host.")
        #else
        do {
            if let key = configuration.exclusiveDeviceKey {
                guard OpenPortDeviceLease.acquire(key: key, owner: leaseID) else {
                    throw DiagnosticTransportError.unavailable("The previous OpenPort connection is still closing. Wait for it to finish, then reconnect.")
                }
                ownsLease = true
            }
            try startJournal()
            let child = Process()
            let key = configuration.exclusiveDeviceKey
            let owner = leaseID
            child.terminationHandler = { _ in
                if let key { OpenPortDeviceLease.release(key: key, owner: owner) }
            }
            child.executableURL = configuration.helperURL
            child.arguments = configuration.helperArguments
            let stdinPipe = Pipe(), stdoutPipe = Pipe(), stderrPipe = Pipe()
            child.standardInput = stdinPipe
            child.standardOutput = stdoutPipe
            child.standardError = stderrPipe
            input = stdinPipe; output = stdoutPipe; errors = stderrPipe; process = child
            try child.run()
            // Close the parent's unused ends so EOF really means that the helper exited.
            try stdinPipe.fileHandleForReading.close()
            try stdoutPipe.fileHandleForWriting.close()
            try stderrPipe.fileHandleForWriting.close()
            let operation = configuration.mixedCAN ? "openMixedCAN" : (configuration.passiveCAN ? "openCAN" : "open")
            let event = try transact(DiagnosticHelperCommand(id: nextID(), operation: operation,
                libraryPath: configuration.libraryURL.path, endpoint: configuration.endpoint),
                timeout: configuration.startupTimeout, expectedKind: "opened")
            guard let info = event.adapter else {
                throw DiagnosticTransportError.malformed("Helper did not return adapter information.")
            }
            adapter = info
            state = .open
            return info
        } catch {
            abort(reason: error.localizedDescription)
            throw error
        }
        #endif
    }

    public func exchange(_ payload: [UInt8], endpoint: DiagnosticEndpoint,
                         timeout: TimeInterval) throws -> DiagnosticReply {
        guard let reply = try exchange(payload, endpoint: endpoint, timeout: timeout, identification: false) else {
            throw DiagnosticTransportError.malformed("The diagnostic exchange returned no result.")
        }
        return reply
    }

    func identifySSM4(endpoint: DiagnosticEndpoint, timeout: TimeInterval) throws -> DiagnosticReply? {
        try exchange([0x22, 0xF1, 0x00], endpoint: endpoint, timeout: timeout, identification: true)
    }

    func identificationVoltage() throws -> Double {
        lock.lock(); defer { lock.unlock() }
        return try readVoltageLocked()
    }

    private func readVoltageLocked() throws -> Double {
        guard state == .open else { throw DiagnosticTransportError.disconnected }
        #if os(Windows)
        throw DiagnosticTransportError.unavailable("The native helper is not available on this platform.")
        #else
        do {
            let event = try transact(.init(id: nextID(), operation: "identificationVoltage"),
                                     timeout: 1, expectedKind: "voltage")
            guard let millivolts = event.millivolts else {
                throw DiagnosticTransportError.malformed("The helper returned no supply voltage.")
            }
            return Double(millivolts) / 1000
        } catch {
            abort(reason: error.localizedDescription)
            throw error
        }
        #endif
    }

    public func passiveSupplyVoltage() throws -> Double {
        guard configuration.passiveCAN || configuration.mixedCAN else {
            throw DiagnosticTransportError.invalidRequest("A passive CAN connection is required.")
        }
        return try identificationVoltage()
    }

    /// A pending ECU reply must not prevent delivery of broadcasts. Leave the
    /// check due when busy so the dashboard retries on its next capture tick.
    public func dashboardSupplyVoltageIfIdle() throws -> Double? {
        guard configuration.passiveCAN || configuration.mixedCAN else {
            throw DiagnosticTransportError.invalidRequest("A CAN receive connection is required.")
        }
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        return try readVoltageLocked()
    }

    public func readDashboardCAN() throws -> [CANFrame] {
        guard configuration.passiveCAN || configuration.mixedCAN else {
            throw DiagnosticTransportError.invalidRequest("A CAN receive connection is required.")
        }
        if configuration.mixedCAN {
            // An in-flight diagnostic transaction pumps broadcasts into this
            // mailbox. Its ECU deadline must never hold up the capture loop.
            guard isOpen else { throw DiagnosticTransportError.disconnected }
            let frames = takeBroadcasts()
            if !frames.isEmpty { return frames }
            if !lock.try() { return [] }
        } else {
            lock.lock()
        }
        defer { lock.unlock() }
        guard state == .open else { throw DiagnosticTransportError.disconnected }
        // A diagnostic exchange could have completed between checking the
        // mailbox and acquiring the IPC lock. Deliver older frames first.
        if configuration.mixedCAN {
            let frames = takeBroadcasts()
            if !frames.isEmpty { return frames }
        }
        #if os(Windows)
        throw DiagnosticTransportError.unavailable("The native helper is not available on this platform.")
        #else
        do {
            let event = try transact(.init(id: nextID(), operation: "readCAN"),
                                     timeout: 0.75, expectedKind: "canFrames")
            return try validatedFrames(event)
        } catch {
            abort(reason: error.localizedDescription)
            throw error
        }
        #endif
    }

    private func takeBroadcasts() -> [CANFrame] {
        broadcastsLock.lock(); defer { broadcastsLock.unlock() }
        let pending = broadcasts
        broadcasts = []
        return pending
    }

    private func validatedFrames(_ event: DiagnosticHelperEvent) throws -> [CANFrame] {
        guard let frames = event.frames, frames.count <= Int(SS_J2534_CAN_BATCH),
              frames.allSatisfy({ !$0.isExtended && $0.payload.count <= 8 && $0.receivedUptime?.isFinite == true
                  && (ForesterCANDashboard.broadcastMessageIDs.contains($0.messageID)
                      || OpenPortMixedCapture.comparisonIDs.contains($0.messageID)) }) else {
            throw DiagnosticTransportError.malformed("The helper returned invalid dashboard CAN frames.")
        }
        return frames
    }

    private func queueBroadcasts(_ event: DiagnosticHelperEvent) throws {
        let frames = try validatedFrames(event)
        broadcastsLock.lock(); defer { broadcastsLock.unlock() }
        guard frames.count <= 4096 - broadcasts.count else {
            throw DiagnosticTransportError.malformed("Dashboard capture overflowed during a diagnostic exchange.")
        }
        broadcasts.append(contentsOf: frames)
    }

    private func exchange(_ payload: [UInt8], endpoint: DiagnosticEndpoint,
                          timeout: TimeInterval, identification: Bool) throws -> DiagnosticReply? {
        lock.lock(); defer { lock.unlock() }
        guard state == .open else { throw DiagnosticTransportError.disconnected }
        guard !configuration.passiveCAN else {
            throw DiagnosticTransportError.invalidRequest("Diagnostic requests require a separate diagnostic connection.")
        }
        try endpoint.validate()
        guard endpoint.baudRate == configuration.endpoint.baudRate,
              endpoint.extendedID == configuration.endpoint.extendedID else {
            throw DiagnosticTransportError.invalidRequest("Changing CAN bitrate or address width requires an explicit new connection.")
        }
        guard !payload.isEmpty, payload.count <= 4095, timeout.isFinite, (0.05...10).contains(timeout) else {
            throw DiagnosticTransportError.invalidRequest("A diagnostic request needs 1–4095 bytes and a timeout of 0.05–10 seconds.")
        }
        #if os(Windows)
        throw DiagnosticTransportError.unavailable("The native helper is not available on this platform.")
        #else
        do {
            let event = try transact(.init(id: nextID(), operation: identification ? "identifySSM4" : "exchange",
                endpoint: endpoint, payload: identification ? nil : payload,
                timeoutMilliseconds: UInt32((timeout * 1000).rounded(.up))),
                timeout: timeout + 0.35, expectedKind: "reply", alternativeKind: identification ? "noReply" : nil)
            if event.kind == "noReply", event.reply == nil { return nil }
            guard let reply = event.reply, reply.responseID == endpoint.responseID,
                  !reply.payload.isEmpty, reply.payload.count <= 4095 else {
                throw DiagnosticTransportError.malformed("Helper returned an invalid or incorrectly routed diagnostic reply.")
            }
            return reply
        } catch DiagnosticTransportError.preSendBacklog {
            // The helper is healthy and returned before writing. It can still receive broadcasts.
            throw DiagnosticTransportError.preSendBacklog
        } catch {
            // Never invoke a possibly wedged driver's Close/Disconnect or reconnect automatically.
            abort(reason: error.localizedDescription)
            throw error
        }
        #endif
    }

    public func close() {
        lock.lock(); defer { lock.unlock() }
        #if !os(Windows)
        if state == .open {
            do {
                _ = try transact(.init(id: nextID(), operation: "close"), timeout: 2, expectedKind: "closed")
                state = .closed
            } catch { abort(reason: error.localizedDescription) }
        } else if state == .idle { state = .closed }
        disposeChild()
        #endif
        try? journal?.close()
        journal = nil
        try? stopMixedCapture()
    }

    deinit {
        #if !os(Windows)
        disposeChild()
        #endif
        try? journal?.close()
        try? stopMixedCapture()
    }

    private func nextID() -> UInt64 { sequence += 1; return sequence }

    private func startJournal() throws {
        let fm = FileManager.default
        let directory = journalURL.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        guard !fm.fileExists(atPath: journalURL.path),
              fm.createFile(atPath: journalURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw DiagnosticTransportError.unavailable("Cannot create a new diagnostic journal at \(journalURL.path).")
        }
        journal = try FileHandle(forWritingTo: journalURL)
    }

    private struct JournalEntry: Encodable {
        var time: Date
        var direction: String
        var content: String
    }

    private func record(_ direction: String, _ data: Data) throws {
        guard let journal else { throw DiagnosticTransportError.unavailable("Diagnostic journal is unavailable.") }
        var line = try encoder.encode(JournalEntry(time: Date(), direction: direction,
                                                  content: String(decoding: data, as: UTF8.self)))
        line.append(0x0A)
        try journal.write(contentsOf: line)
    }

    #if !os(Windows)
    private func transact(_ requested: DiagnosticHelperCommand, timeout: TimeInterval,
                          expectedKind: String, alternativeKind: String? = nil) throws -> DiagnosticHelperEvent {
        guard let input, let output, let process, process.isRunning else {
            throw DiagnosticTransportError.unavailable("The diagnostics helper has exited.")
        }
        var command = requested
        let isDiagnostic = command.operation == "exchange" || command.operation == "identifySSM4"
        let capture = isDiagnostic || command.operation == "readCAN" ? currentCapture : nil
        if capture != nil { command.captureRaw = true }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var commandData = try encoder.encode(command)
        commandData.append(0x0A)
        let journalTransaction = command.operation != "readCAN"
        // Dashboard reads are continuous. Keep setup and all errors without logging every refresh.
        if journalTransaction { try record("command", commandData) }
        let written = commandData.withUnsafeBytes { buffer in
            ss_ipc_write(input.fileHandleForWriting.fileDescriptor,
                         buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count,
                         UInt(min(1000, max(1, timeout * 1000))))
        }
        guard written == commandData.count else { throw DiagnosticTransportError.timeout("Writing to diagnostic helper") }
        var bytes = [UInt8](repeating: 0, count: 8192)
        while true {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw DiagnosticTransportError.timeout(command.operation)
            }
            while let end = inputBuffer.firstIndex(of: 0x0A) {
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    throw DiagnosticTransportError.timeout(command.operation)
                }
                let line = inputBuffer.prefix(upTo: end)
                inputBuffer.removeSubrange(...end)
                let event: DiagnosticHelperEvent
                do { event = try decoder.decode(DiagnosticHelperEvent.self, from: Data(line)) }
                catch {
                    try record("helper", Data(line))
                    throw DiagnosticTransportError.malformed("Invalid diagnostic helper message: \(error.localizedDescription)")
                }
                guard event.schemaVersion == 1, event.id == command.id else {
                    try record("helper", Data(line))
                    throw DiagnosticTransportError.malformed("Stale or incompatible diagnostic helper response.")
                }
                if event.kind == "rawCapture", let capture {
                    guard let frames = event.frames, !frames.isEmpty, frames.count <= Int(SS_J2534_CAN_BATCH),
                          let ticks = event.frameAdapterTimestamps, ticks.count == frames.count,
                          frames.allSatisfy({ frame in
                              guard let time = frame.receivedUptime, time >= 0,
                                    time < Double(UInt64.max) / 1_000_000 else { return false }
                              return frame.interface == "openport" && frame.payload.count <= 8
                                  && frame.messageID <= (frame.isExtended ? 0x1FFFFFFF : 0x7FF)
                          }) else {
                        throw DiagnosticTransportError.malformed("The helper returned invalid raw capture frames.")
                    }
                    try capture.appendBatch(frames, timestamps: ticks)
                    continue
                }
                if event.kind == "broadcasts", configuration.mixedCAN,
                   command.operation == "exchange" || command.operation == "identifySSM4" {
                    do { try queueBroadcasts(event) }
                    catch {
                        try record("helper", Data(line))
                        throw error
                    }
                    continue
                }
                if journalTransaction { try record("helper", Data(line)) }
                if event.kind == "trace" {
                    if event.operation == "tx", event.code == 0, let capture, let endpoint = command.endpoint {
                        let payload = command.operation == "identifySSM4" ? [0x22, 0xF1, 0] : command.payload
                        try capture.diagnostic("request", id: command.id, endpoint: endpoint,
                                               payload: payload, uptime: event.uptimeMicroseconds)
                    }
                    continue
                }
                if event.kind == "preSendBacklog", event.operation == command.operation,
                   command.operation == "exchange" || command.operation == "identifySSM4",
                   event.code == Int(SS_J2534_RX_BACKLOG) {
                    try drainStderr()
                    throw DiagnosticTransportError.preSendBacklog
                }
                if event.kind == "error" {
                    if !journalTransaction { try record("helper", Data(line)) }
                    if event.code == -2 { throw DiagnosticTransportError.timeout(event.operation ?? command.operation) }
                    if event.code == -3 { throw DiagnosticTransportError.malformed(event.detail ?? "Driver returned malformed data.") }
                    throw DiagnosticTransportError.driver(operation: event.operation ?? command.operation,
                        code: event.code ?? -1, detail: event.detail ?? "Unknown helper error")
                }
                guard event.kind == expectedKind || event.kind == alternativeKind else {
                    throw DiagnosticTransportError.malformed("Unexpected helper event \(event.kind).")
                }
                if isDiagnostic, let capture, let endpoint = command.endpoint {
                    if event.kind == "noReply" {
                        try capture.diagnostic("noReply", id: command.id, endpoint: endpoint, uptime: event.uptimeMicroseconds)
                    } else if let reply = event.reply, reply.responseID == endpoint.responseID,
                              !reply.payload.isEmpty, reply.payload.count <= 4095 {
                        try capture.diagnostic("response", id: command.id, endpoint: endpoint,
                                               payload: reply.payload, uptime: event.uptimeMicroseconds,
                                               timestamp: reply.adapterTimestampMicroseconds)
                    }
                }
                try drainStderr()
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    throw DiagnosticTransportError.timeout(command.operation)
                }
                return event
            }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw DiagnosticTransportError.timeout(command.operation) }
            // Drain only a bounded stderr chunk per turn. Driver logging cannot prevent deadline checks.
            if let errors {
                let n = ss_ipc_read(errors.fileHandleForReading.fileDescriptor, &bytes, bytes.count, 0)
                if n > 0 { try record("stderr", Data(bytes.prefix(Int(n)))) }
            }
            let count = ss_ipc_read(output.fileHandleForReading.fileDescriptor, &bytes, bytes.count,
                                    UInt(min(50, max(1, remaining * 1000))))
            if count < 0 { throw DiagnosticTransportError.unavailable("Diagnostic helper exited before completing \(command.operation).") }
            if count > 0 { inputBuffer.append(contentsOf: bytes.prefix(Int(count))) }
            guard inputBuffer.count <= 65_536 else {
                throw DiagnosticTransportError.malformed("Diagnostic helper exceeded the IPC message size limit.")
            }
        }
    }

    /// Up to 64 KiB already buffered by stderr; never wait for more bytes or let a flood
    /// postpone disposal. The terminal fault is written after this tail so it remains last.
    private func drainStderr() throws {
        guard let errors else { return }
        var bytes = [UInt8](repeating: 0, count: 8192)
        for _ in 0..<8 {
            let count = ss_ipc_read(errors.fileHandleForReading.fileDescriptor, &bytes, bytes.count, 0)
            guard count > 0 else { return }
            try record("stderr", Data(bytes.prefix(Int(count))))
        }
    }

    private func abort(reason: String) {
        state = .faulted
        adapter = nil
        if let process, process.isRunning { ss_kill_process(process.processIdentifier) }
        try? drainStderr()
        try? record("fault", Data(reason.utf8))
        try? stopMixedCapture(fault: reason)
        disposeChild()
        try? journal?.close()
        journal = nil
    }

    private func disposeChild() {
        if let process, process.isRunning { ss_kill_process(process.processIdentifier) }
        // A live child retains the device lease until Foundation observes its termination.
        // On launch failure (or an already exited child), there is no process left to own it.
        if ownsLease, process?.isRunning != true, let key = configuration.exclusiveDeviceKey {
            OpenPortDeviceLease.release(key: key, owner: leaseID)
        }
        ownsLease = false
        // No waitUntilExit(): a vendor driver is never allowed to make this queue wait indefinitely.
        try? input?.fileHandleForWriting.close()
        try? output?.fileHandleForReading.close()
        try? errors?.fileHandleForReading.close()
        process = nil; input = nil; output = nil; errors = nil
        inputBuffer.removeAll(keepingCapacity: false)
    }
    #endif
}

/// Shared across sessions: a new helper cannot open the same single-device driver while a
/// cancelled connection is still inside a bounded call or waiting for process termination.
enum OpenPortDeviceLease {
    private static let lock = NSLock()
    private static var owners: [String: UUID] = [:]
    private static var legacyOwners: [String: UUID] = [:]
    static func acquire(key: String, owner: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard owners[key] == nil else { return false }
        if key == "openport-native", !legacyOwners.isEmpty { return false }
        owners[key] = owner
        return true
    }
    static func acquireLegacy(path: String, owner: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard owners["openport-native"] == nil, legacyOwners[path] == nil else { return false }
        legacyOwners[path] = owner
        return true
    }
    static func releaseLegacy(path: String, owner: UUID) {
        lock.lock(); defer { lock.unlock() }
        if legacyOwners[path] == owner { legacyOwners[path] = nil }
    }
    static func release(key: String, owner: UUID) {
        lock.lock(); defer { lock.unlock() }
        if owners[key] == owner { owners[key] = nil }
    }
}
