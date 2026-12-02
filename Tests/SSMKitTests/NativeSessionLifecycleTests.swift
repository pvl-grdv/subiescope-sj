import Foundation
import Testing
@testable import SSMKit

@Suite("Native session ownership", .serialized)
struct NativeSessionLifecycleTests {
    @Test func cancellingDuringStartupPreventsPIDAndVINRequests() async throws {
        let transport = DelayedStartupTransport()
        let client = DiagnosticOBDClient(transport: transport, minimumRequestInterval: 0)
        let session = OBDSession(client: client)
        let connecting = Task { try await session.connect() }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while !transport.entered && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(transport.entered)
        session.close() // Cancellation flag is immediate; queue cleanup follows startup.
        transport.release.signal()
        do {
            _ = try await connecting.value
            Issue.record("Cancelled startup was installed as a connection")
        } catch { #expect(error is CancellationError) }
        _ = try await session.run { _ in true }
        #expect(transport.requests.isEmpty)
        #expect(!transport.isOpen)
    }

    @Test func nativeAndLegacyPathsSharePhysicalAdapterOwnership() throws {
        let native = UUID(), legacy = UUID()
        let path = "/synthetic/openport-\(UUID().uuidString)"
        #expect(OpenPortDeviceLease.acquire(key: "openport-native", owner: native))
        defer { OpenPortDeviceLease.release(key: "openport-native", owner: native) }
        // The unavailable fake path must not even be opened while native owns the cable.
        let device = OpenPort(path: path)
        #expect(throws: DiagnosticTransportError.self) { try device.open() }
        #expect(!OpenPortDeviceLease.acquireLegacy(path: path, owner: legacy))
        OpenPortDeviceLease.release(key: "openport-native", owner: native)
        #expect(OpenPortDeviceLease.acquireLegacy(path: path, owner: legacy))
        defer { OpenPortDeviceLease.releaseLegacy(path: path, owner: legacy) }
        #expect(!OpenPortDeviceLease.acquire(key: "openport-native", owner: native))
        #expect(!OpenPortDeviceLease.acquireLegacy(path: path, owner: UUID()))
    }

    #if !os(Windows)
    @Test func aDeviceLeaseRejectsASecondHelperUntilTheFirstExits() async throws {
        let key = "synthetic-device-\(UUID().uuidString)"
        let opened = DiagnosticHelperEvent(id: 1, kind: "opened", adapter: .init(name: "Fixture", version: "1"))
        let body = try HelperProcessFixture.command(events: [opened])
            + HelperProcessFixture.command(events: [.init(id: 2, kind: "closed")])
        let first = try HelperProcessFixture(body: body, exclusiveDeviceKey: key)
        defer { first.cleanup() }
        _ = try first.transport.open()
        let second = try HelperProcessFixture(body: body, exclusiveDeviceKey: key)
        defer { second.cleanup() }
        #expect(throws: DiagnosticTransportError.self) { try second.transport.open() }
        #expect(!FileManager.default.fileExists(atPath: second.captureURL.path))
        #expect(first.transport.isOpen)
        first.transport.close()

        // Foundation observes termination asynchronously. New transport instances may be
        // explicitly retried by this test; production never reconnects itself.
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        var reopened = false
        while ProcessInfo.processInfo.systemUptime < deadline && !reopened {
            let next = try HelperProcessFixture(body: body, exclusiveDeviceKey: key)
            defer { next.cleanup() }
            do { _ = try next.transport.open(); reopened = true; next.transport.close() }
            catch { try await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(reopened, "The device lease must be released after the owned process terminates")
    }
    #endif

    #if os(macOS)
    private final class TestBundleAnchor: NSObject {}

    @Test func builtHelperExchangesThroughTheRealBridgeAndSyntheticDylib() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let products = Bundle(for: TestBundleAnchor.self).bundleURL.deletingLastPathComponent()
        let helper = products.appendingPathComponent("subiescope-diagnostics-helper")
        #expect(FileManager.default.isExecutableFile(atPath: helper.path), "swift test must build the helper executable product")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("subiescope-native-helper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = directory.appendingPathComponent("fake-j2534.dylib")
        func buildDriver(at output: URL, flags: [String] = []) throws {
            let compiler = Process()
            compiler.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
            compiler.arguments = ["-std=c11", "-dynamiclib", "-fPIC", "-Wall", "-Wextra", "-Werror"] + flags
                + [root.appendingPathComponent("Tests/Fixtures/fake-j2534.c").path, "-o", output.path]
            let diagnostics = Pipe()
            compiler.standardError = diagnostics
            try compiler.run()
            compiler.waitUntilExit()
            let detail = String(decoding: diagnostics.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            try #require(compiler.terminationStatus == 0, "Synthetic driver compilation: \(detail)")
        }
        let releaseMixedReply = directory.appendingPathComponent("release-mixed-reply")
        try buildDriver(at: library, flags: ["-DFAKE_MIXED_REPLY_GATE=\"\(releaseMixedReply.path)\""])
        let transport = J2534DiagnosticTransport(configuration: .init(helperURL: helper, libraryURL: library,
            journalURL: directory.appendingPathComponent("journal.jsonl"), exclusiveDeviceKey: nil))
        defer { transport.close() }
        let adapter = try transport.open()
        #expect(adapter.version.contains("synthetic-driver"))
        #expect(adapter.voltage == 12.345)
        let endpoint = DiagnosticEndpoint(requestID: 0x753, responseID: 0x75B)
        let reply = try transport.exchange([0x22, 0xF1, 0x90], endpoint: endpoint, timeout: 5)
        #expect(reply.responseID == endpoint.responseID)
        #expect(reply.payload == [0x62, 0xF1, 0x90, 0x5A])
        #expect(reply.adapterTimestampMicroseconds == 0x12345678)
        transport.close()
        #expect(!transport.isOpen)

        let passiveJournal = directory.appendingPathComponent("passive.jsonl")
        let passive = J2534DiagnosticTransport(configuration: .init(helperURL: helper, libraryURL: library,
            journalURL: passiveJournal, exclusiveDeviceKey: nil, passiveCAN: true))
        defer { passive.close() }
        #expect(try passive.open().voltage == 12.345)
        #expect(throws: DiagnosticTransportError.self) {
            try passive.exchange([0x01, 0x0C], endpoint: .engine, timeout: 0.5)
        }
        var dashboard = try ForesterCANDashboard(profile: CANProfile.foresterSJ2017Thermal())
        let frames = try passive.readDashboardCAN()
        #expect(frames.map(\.messageID) == [0x140, 0xD4, 0x149, 0x360, 0x368, 0x140, 0x152])
        let timestamps = try frames.map { try #require($0.receivedUptime) }
        let first = try #require(timestamps.first)
        let last = try #require(timestamps.last)
        #expect(abs((last - first) - 0.0006) < 0.000001)
        #expect(timestamps == timestamps.sorted())
        #expect(ProcessInfo.processInfo.systemUptime >= last)
        let observations = zip(frames, timestamps).map { dashboard.ingest($0.0, at: $0.1) }
        #expect(observations.compactMap(\.rpm) == [1500, 1000])
        let readings = dashboard.snapshot(at: last)
        #expect(readings.speedKPH == 59.2)
        #expect(readings.parkingLightSwitch == true && readings.headlightSwitch == false)
        #expect(readings.oilC == 61 && readings.coolantC == 81 && readings.cvtfC == 23)
        #expect(readings.requestedRPM == 800 && readings.atOilTempCommand == true && readings.coldShiftRequest == true)
        #expect(try passive.readDashboardCAN().isEmpty)
        #expect(dashboard.snapshot(at: last + 0.6) == ForesterThermalReadings())
        passive.close()
        let trace = try String(contentsOf: passiveJournal, encoding: .utf8)
        #expect(trace.contains("openCAN"))
        #expect(!trace.contains("PassThruWriteMsgs"))

        let mixedJournal = directory.appendingPathComponent("mixed.jsonl")
        let mixed = J2534DiagnosticTransport(configuration: .init(helperURL: helper, libraryURL: library,
            journalURL: mixedJournal, exclusiveDeviceKey: nil, mixedCAN: true))
        defer { mixed.close() }
        #expect(try mixed.open().voltage == 12.345)
        #expect(try mixed.readDashboardCAN().map(\.messageID) == frames.map(\.messageID))
        let beforePolling = try String(contentsOf: mixedJournal, encoding: .utf8)
        #expect(!beforePolling.contains("PassThruConnect(ISO15765)"))
        #expect(!beforePolling.contains("PassThruWriteMsgs"))

        // Hold the ECU reply until the parent has actually observed the in-flight
        // CVTF broadcast. A loaded runner may schedule the two processes far apart.
        let transaction = Task.detached {
            try mixed.exchange([0x22, 0xF1, 0x90], endpoint: endpoint, timeout: 5)
        }
        var during: [CANFrame] = []
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        while during.isEmpty && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(3))
            during = try mixed.readDashboardCAN()
        }
        #expect(during.map(\.messageID) == [0x368])
        #expect(try mixed.dashboardSupplyVoltageIfIdle() == nil)
        try Data().write(to: releaseMixedReply)
        let mixedReply = try await transaction.value
        #expect(mixedReply.payload == reply.payload && mixedReply.responseID == endpoint.responseID)
        #expect(try mixed.readDashboardCAN().map(\.messageID) == [0x360])
        #expect(try mixed.readDashboardCAN().isEmpty)
        #expect(try mixed.dashboardSupplyVoltageIfIdle() == 12.345)
        mixed.close()
        let afterPolling = try String(contentsOf: mixedJournal, encoding: .utf8)
        #expect(afterPolling.contains("openMixedCAN"))
        #expect(afterPolling.contains("PassThruConnect(ISO15765)"))
        #expect(afterPolling.contains("PassThruWriteMsgs"))

        let busyLibrary = directory.appendingPathComponent("busy-j2534.dylib")
        try buildDriver(at: busyLibrary, flags: ["-DFAKE_INITIAL_MODE=17"])
        let busyJournal = directory.appendingPathComponent("busy.jsonl")
        let busy = J2534DiagnosticTransport(configuration: .init(helperURL: helper, libraryURL: busyLibrary,
            journalURL: busyJournal, exclusiveDeviceKey: nil, mixedCAN: true))
        defer { busy.close() }
        let client = DiagnosticOBDClient(transport: busy, minimumRequestInterval: 0)
        try client.start()
        var console: [String] = []
        client.traffic = { _, text in console.append(text) }
        #expect(throws: DiagnosticTransportError.preSendBacklog) {
            try client.request([0x22, 0xF1, 0x90], endpoint: endpoint, timeout: 0.5)
        }
        #expect(throws: DiagnosticTransportError.preSendBacklog) {
            try client.identifySSM4(.init(endpoint: endpoint, candidates: []))
        }
        #expect(client.requestCount == 0 && console.isEmpty)
        #expect(busy.isOpen)
        #expect(try busy.dashboardSupplyVoltageIfIdle() == 12.345)
        #expect(try !busy.readDashboardCAN().isEmpty)
        busy.close()
        let busyTrace = try String(contentsOf: busyJournal, encoding: .utf8)
        #expect(busyTrace.components(separatedBy: "preSendBacklog").count == 3)
        #expect(!busyTrace.contains("PassThruWriteMsgs"))
    }
    #endif
}

private final class DelayedStartupTransport: DiagnosticTransport, @unchecked Sendable {
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var openState = false
    private var enteredState = false
    private var sent: [[UInt8]] = []
    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return openState }
    var entered: Bool { lock.lock(); defer { lock.unlock() }; return enteredState }
    var requests: [[UInt8]] { lock.lock(); defer { lock.unlock() }; return sent }
    func open() throws -> DiagnosticAdapterInfo {
        lock.lock(); enteredState = true; lock.unlock()
        guard release.wait(timeout: .now() + 4) == .success else {
            throw DiagnosticTransportError.timeout("synthetic startup")
        }
        lock.lock(); openState = true; lock.unlock()
        return .init(name: "Synthetic delayed adapter", version: "1")
    }
    func exchange(_ payload: [UInt8], endpoint: DiagnosticEndpoint, timeout: TimeInterval) throws -> DiagnosticReply {
        lock.lock(); sent.append(payload); lock.unlock()
        throw DiagnosticTransportError.malformed("No exchange should run after startup cancellation")
    }
    func close() { lock.lock(); openState = false; lock.unlock() }
}
