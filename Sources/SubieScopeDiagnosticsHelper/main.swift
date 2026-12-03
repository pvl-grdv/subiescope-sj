import Foundation
import SSMKit
import CJ2534

#if os(Windows)
fputs("The native J2534 helper is currently available on macOS.\n", stderr)
exit(1)
#else
#if os(macOS)
import Darwin
#else
import Glibc
#endif

// This is the only Swift executable that loads the vendor J2534 library.
// Stdout is reserved for versioned IPC; driver stderr is retained by the parent journal.
private var currentCommandID: UInt64 = 0
private var capturesRawFrames = false
private let encoder = JSONEncoder()
private let decoder = JSONDecoder()

private func emit(_ event: DiagnosticHelperEvent) {
    do {
        var line = try encoder.encode(event)
        line.append(0x0A)
        try FileHandle.standardOutput.write(contentsOf: line)
    } catch { exit(74) }
}

private func trace(_ operation: UnsafePointer<CChar>?, _ code: Int,
                   _ bytes: UnsafePointer<UInt8>?, _ count: Int, _ timestamp: UInt) {
    let data = bytes.map { Array(UnsafeBufferPointer(start: $0, count: min(count, 4128))) }
    emit(.init(id: currentCommandID, kind: "trace", operation: operation.map(String.init(cString:)),
               code: code, bytes: data, adapterTimestampMicroseconds: UInt64(timestamp),
               uptimeMicroseconds: OpenPortMixedCapture.hostUptimeMicroseconds()))
}

private var driver: OpaquePointer?
private var openedEndpoint: DiagnosticEndpoint?
private var receivesCAN = false
private var broadcastClock = J2534ReceiveClock()
private let liveCANIDs = Set(ForesterCANDashboard.broadcastMessageIDs).union(OpenPortMixedCapture.comparisonIDs)

private func dashboardFrames<Frames: Collection>(_ received: Frames) -> [CANFrame]
where Frames.Element == ss_j2534_can_frame {
    let ticks = received.map { UInt32(truncatingIfNeeded: $0.timestamp) }
    let times = broadcastClock.times(for: ticks, readAt: ProcessInfo.processInfo.systemUptime)
    let frames = zip(received, times).compactMap { input, uptime -> CANFrame? in
        var frame = input
        let id = UInt32(frame.id)
        let extended = frame.is_extended != 0
        guard capturesRawFrames || (!extended && liveCANIDs.contains(id)) else { return nil }
        let payload = withUnsafeBytes(of: &frame.data) { Array($0.prefix(frame.length)) }
        return CANFrame(interface: "openport", messageID: id, isExtended: extended,
                        payload: payload, receivedUptime: uptime)
    }
    if capturesRawFrames, !frames.isEmpty {
        emit(.init(id: currentCommandID, kind: "rawCapture", frames: frames, frameAdapterTimestamps: ticks))
    }
    return frames.filter { !$0.isExtended && liveCANIDs.contains($0.messageID) }
}

// Emitted inside an active exchange, before its eventual reply. The parent
// dispatches this event directly to the reader and preserves its timestamps.
private func receiveDuringExchange(_ frames: UnsafePointer<ss_j2534_can_frame>?, _ count: Int) {
    let batch = dashboardFrames(UnsafeBufferPointer(start: frames, count: count))
    if !batch.isEmpty { emit(.init(id: currentCommandID, kind: "broadcasts", frames: batch)) }
}

private func fail(_ operation: String, _ code: Int, _ detail: String) -> Never {
    emit(.init(id: currentCommandID, kind: "error", operation: operation, code: code, detail: detail))
    // No vendor Close/Disconnect/Reset on the fault path. Process exit releases this helper's resources.
    if let driver { ss_j2534_destroy(driver) }
    exit(1)
}

private func handle(_ command: DiagnosticHelperCommand) -> Bool {
    currentCommandID = command.id
    capturesRawFrames = command.captureRaw == true
    guard command.schemaVersion == 1 else { fail(command.operation, -3, "Unsupported IPC version") }
    switch command.operation {
    case "open", "openCAN", "openMixedCAN":
        guard driver == nil, let path = command.libraryPath, let endpoint = command.endpoint else {
            fail("open", -3, "Invalid or repeated open command")
        }
        do { try endpoint.validate() } catch { fail("open", -3, error.localizedDescription) }
        var errorBuffer = [CChar](repeating: 0, count: 2048)
        driver = path.withCString { ss_j2534_create($0, &errorBuffer, errorBuffer.count) }
        guard let driver else { fail("load", -4, String(cString: errorBuffer)) }
        ss_j2534_set_trace(driver, trace)
        // The pinned driver selects its single USB device and ignores pName. Do not pretend a
        // selected serial port picks an OP2; the UI requires only one OpenPort to be attached.
        receivesCAN = command.operation != "open"
        let status: Int
        switch command.operation {
        case "openMixedCAN":
            guard endpoint.baudRate == 500_000, !endpoint.extendedID else {
                fail("open", -3, "Mixed CAN requires standard identifiers at 500 kbit/s")
            }
            status = ss_j2534_open_mixed(driver, receiveDuringExchange)
        case "openCAN":
            status = ss_j2534_open_can(driver)
        default:
            status = ss_j2534_open(driver, nil, UInt(endpoint.baudRate), endpoint.extendedID ? 1 : 0)
        }
        guard status == 0 else { fail("open", status, String(cString: ss_j2534_error(driver))) }
        if command.operation != "openCAN" { openedEndpoint = endpoint }
        var millivolts: UInt = 0
        let voltageStatus = ss_j2534_voltage(driver, &millivolts)
        // A documented unsupported IOCTL is optional. A timeout/disconnected device is not.
        guard voltageStatus == 0 || voltageStatus == 1 || voltageStatus == 15 else {
            fail("voltage", voltageStatus, String(cString: ss_j2534_error(driver)))
        }
        let info = DiagnosticAdapterInfo(name: "OpenPort 2.0 · native J2534",
            version: String(cString: ss_j2534_version(driver)),
            voltage: voltageStatus == 0 ? Double(millivolts) / 1000 : nil)
        emit(.init(id: command.id, kind: "opened", adapter: info))
    case "identificationVoltage":
        guard let driver else { fail(command.operation, -3, "The adapter is disconnected") }
        var millivolts: UInt = 0
        let status = ss_j2534_voltage(driver, &millivolts)
        guard status == 0 else { fail(command.operation, status, String(cString: ss_j2534_error(driver))) }
        emit(.init(id: command.id, kind: "voltage", millivolts: millivolts))
    case "readCAN":
        guard let driver, receivesCAN else { fail(command.operation, -3, "A passive CAN connection is required") }
        var received = [ss_j2534_can_frame](repeating: .init(), count: Int(SS_J2534_CAN_BATCH))
        var count = 0
        let status = ss_j2534_read_can(driver, &received, received.count, &count)
        guard status == 0 else { fail(command.operation, status, String(cString: ss_j2534_error(driver))) }
        emit(.init(id: command.id, kind: "canFrames", frames: dashboardFrames(received.prefix(count))))
    case "exchange", "identifySSM4":
        let identification = command.operation == "identifySSM4"
        guard let driver, let openedEndpoint, let endpoint = command.endpoint,
              let timeout = command.timeoutMilliseconds, (50...10_000).contains(timeout),
              endpoint.baudRate == openedEndpoint.baudRate,
              endpoint.extendedID == openedEndpoint.extendedID else {
            fail(command.operation, -3, "Invalid diagnostic request or disconnected adapter")
        }
        do { try endpoint.validate() } catch { fail(command.operation, -3, error.localizedDescription) }
        var response = [UInt8](repeating: 0, count: 4124)
        var count = 0
        var timestamp: UInt = 0
        let status: Int
        if identification {
            status = ss_j2534_identify_ssm4(driver, UInt(endpoint.requestID), UInt(endpoint.responseID),
                &response, response.count, &count, &timestamp, UInt(timeout))
            if status == Int(SS_J2534_NO_REPLY) {
                emit(.init(id: command.id, kind: "noReply", uptimeMicroseconds: OpenPortMixedCapture.hostUptimeMicroseconds()))
                return true
            }
        } else {
            guard let payload = command.payload, (1...4095).contains(payload.count) else {
                fail(command.operation, -3, "Invalid diagnostic payload")
            }
            status = payload.withUnsafeBufferPointer { request in
                ss_j2534_exchange(driver, UInt(endpoint.requestID), UInt(endpoint.responseID),
                    request.baseAddress, request.count, &response, response.count, &count, &timestamp, UInt(timeout))
            }
        }
        if status == Int(SS_J2534_RX_BACKLOG) {
            emit(.init(id: command.id, kind: "preSendBacklog", operation: command.operation,
                       code: status, detail: String(cString: ss_j2534_error(driver))))
            return true
        }
        guard status == 0 else { fail(command.operation, status, String(cString: ss_j2534_error(driver))) }
        guard count > 0, count <= 4095 else { fail(command.operation, -3, "Invalid ISO-TP response length") }
        emit(.init(id: command.id, kind: "reply", reply: DiagnosticReply(responseID: endpoint.responseID,
            payload: Array(response.prefix(count)), receivedAt: Date(), adapterTimestampMicroseconds: UInt64(timestamp)),
            uptimeMicroseconds: OpenPortMixedCapture.hostUptimeMicroseconds()))
    case "close":
        if let driver {
            let status = ss_j2534_close(driver)
            guard status == 0 else { fail("close", status, String(cString: ss_j2534_error(driver))) }
            ss_j2534_destroy(driver)
        }
        driver = nil
        emit(.init(id: command.id, kind: "closed"))
        return false
    default:
        fail(command.operation, -3, "Unknown helper operation")
    }
    return true
}

// Bounded framing, including when invoked outside the application. No unbounded readLine().
var buffer = Data()
var running = true
var input = [UInt8](repeating: 0, count: 8192)
while running {
    // Foundation's read(upToCount:) may keep filling the requested buffer on Darwin.
    // A pipe command is much shorter, and the parent deliberately keeps stdin open.
    // POSIX read returns the available bytes so a complete JSON line runs immediately.
    let count = input.withUnsafeMutableBytes { read(STDIN_FILENO, $0.baseAddress, $0.count) }
    if count < 0 {
        if errno == EINTR { continue }
        break
    }
    if count == 0 { break }
    buffer.append(contentsOf: input.prefix(count))
    guard buffer.count <= 65_536 else { fail("ipc", -3, "IPC input exceeded size limit") }
    while let end = buffer.firstIndex(of: 0x0A), running {
        let line = Data(buffer.prefix(upTo: end))
        buffer.removeSubrange(...end)
        do { running = handle(try decoder.decode(DiagnosticHelperCommand.self, from: line)) }
        catch { fail("ipc", -3, error.localizedDescription) }
    }
}
// EOF is also a fault/parent-exit path: avoid calling into the driver from cleanup.
if let driver { ss_j2534_destroy(driver) }

#endif
