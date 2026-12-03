import Foundation
import Testing
@testable import SSMKit

#if !os(Windows)

/// These tests launch only /bin/sh fixtures. They load no J2534 library and
/// neither open a device nor transmit to a vehicle. Dates and packets are
/// encoded through the same Codable protocol as the real helper.
@Suite("Isolated J2534 helper supervision", .serialized)
struct J2534HelperProcessTests {
    private func opened() -> DiagnosticHelperEvent {
        .init(id: 1, kind: "opened", adapter: .init(name: "Synthetic helper", version: "test", voltage: 12.4))
    }

    private func response(id: UInt64 = 2, responseID: UInt32 = 0x7E8,
                          payload: [UInt8] = [0x41, 0x0C, 0x1A, 0xF8],
                          time: TimeInterval = 1_000) -> DiagnosticHelperEvent {
        .init(id: id, kind: "reply", reply: .init(responseID: responseID, payload: payload,
                                                receivedAt: Date(timeIntervalSince1970: time),
                                                adapterTimestampMicroseconds: 123_456))
    }

    @Test func startupHangHasADeadlineAndCannotReopenTheFaultedSession() throws {
        let fixture = try HelperProcessFixture(body: "exec /bin/sleep 10\n", startupTimeout: 0.1)
        defer { fixture.cleanup() }
        let started = ProcessInfo.processInfo.systemUptime
        #expect(throws: DiagnosticTransportError.timeout("open")) { try fixture.transport.open() }
        #expect(ProcessInfo.processInfo.systemUptime - started < 3)
        #expect(!fixture.transport.isOpen)
        #expect(throws: DiagnosticTransportError.self) { try fixture.transport.open() }
        #expect(throws: DiagnosticTransportError.disconnected) {
            try fixture.transport.exchange([1, 0x0C], endpoint: .engine, timeout: 0.05)
        }
        let entries = try fixture.journalEntries()
        #expect(try fixture.journalCommands(entries).map(\.operation) == ["open"])
        #expect(entries.contains { $0.direction == "fault" })
    }

    @Test func stalledExchangeIsKilledWithoutSendingCloseRetryOrReconnect() throws {
        let body = try HelperProcessFixture.command(events: [opened()])
            + "read_command\nexec /bin/sleep 10\n"
        let fixture = try HelperProcessFixture(body: body)
        defer { fixture.cleanup() }
        _ = try fixture.transport.open()
        let started = ProcessInfo.processInfo.systemUptime
        #expect(throws: DiagnosticTransportError.timeout("exchange")) {
            try fixture.transport.exchange([1, 0x0C], endpoint: .engine, timeout: 0.05)
        }
        #expect(ProcessInfo.processInfo.systemUptime - started < 3)
        #expect(!fixture.transport.isOpen)
        fixture.transport.close()
        #expect(throws: DiagnosticTransportError.self) { try fixture.transport.open() }
        #expect(try fixture.capturedCommands().map(\.operation) == ["open", "exchange"])
        let entries = try fixture.journalEntries()
        #expect(try fixture.journalCommands(entries).last?.payload == [1, 0x0C])
        #expect(entries.last?.direction == "fault")
    }

    @Test func ssm4IdentificationKeepsConnectionAfterSilence() throws {
        let body = try HelperProcessFixture.command(events: [opened()])
            + HelperProcessFixture.command(events: [.init(id: 2, kind: "voltage", millivolts: 12_456)])
            + HelperProcessFixture.command(events: [.init(id: 3, kind: "noReply")])
            + HelperProcessFixture.command(events: [
                response(id: 4, responseID: 0x7E9, payload: [0x62, 0xF1, 0, 1, 2, 3])
            ])
            + HelperProcessFixture.command(events: [.init(id: 5, kind: "closed")])
        let fixture = try HelperProcessFixture(body: body)
        defer { fixture.cleanup() }
        let client = DiagnosticOBDClient(transport: fixture.transport, minimumRequestInterval: 0)
        try client.start()
        #expect(try client.identificationVoltage() == 12.456)
        let silent = SSM4IdentificationTarget(endpoint: .engine, candidates: [])
        guard case .noReply = try client.identifySSM4(silent) else {
            Issue.record("The identification receive window should expire without closing the helper")
            return
        }
        #expect(fixture.transport.isOpen)
        let tcm = SSM4IdentificationTarget(endpoint: .init(requestID: 0x7E1, responseID: 0x7E9), candidates: [
            .init(index: 0, parameters: "dtm", codes: "dtc", patterns: [])
        ])
        guard case .identified(let bytes, let selection?) = try client.identifySSM4(tcm) else {
            Issue.record("The next identification should receive and resolve its own reply")
            return
        }
        #expect(bytes == [1, 2, 3])
        #expect(selection.tableIndex == 0)
        client.close()
        let commands = try fixture.capturedCommands()
        #expect(commands.map(\.operation) == ["open", "identificationVoltage", "identifySSM4", "identifySSM4", "close"])
        #expect(commands[2].payload == nil && commands[3].payload == nil)
    }

    @Test func helperCrashPropagatesAndPreservesLastRequestAndStderr() throws {
        let crashDetail = "synthetic driver's final crash detail\n"
        let body = try HelperProcessFixture.command(events: [opened()]) + "read_command\n"
            + HelperProcessFixture.stderr(crashDetail) + "exit 23\n"
        let fixture = try HelperProcessFixture(body: body)
        defer { fixture.cleanup() }
        _ = try fixture.transport.open()
        #expect(throws: DiagnosticTransportError.self) {
            try fixture.transport.exchange([0x22, 0x10, 0x22], endpoint: .engine, timeout: 0.1)
        }
        #expect(!fixture.transport.isOpen)
        #expect(throws: DiagnosticTransportError.disconnected) {
            try fixture.transport.exchange([1, 5], endpoint: .engine, timeout: 0.1)
        }
        let entries = try fixture.journalEntries()
        #expect(try fixture.journalCommands(entries).map(\.payload) == [nil, [0x22, 0x10, 0x22]])
        #expect(entries.filter { $0.direction == "stderr" }.map(\.content).joined() == crashDetail)
        #expect(entries.contains { $0.direction == "fault" })
        #expect(try fixture.capturedCommands().count == 2)
    }

    @Test func mixedCaptureKeepsUnknownRawFramesAtIdleAndDuringReadThroughUnplug() throws {
        let shortBrakeFrame = CANFrame(interface: "openport", messageID: 0x0D3,
                                       payload: [1, 2, 3, 4, 5, 6, 7], receivedUptime: 50)
        let rawIdle = DiagnosticHelperEvent(id: 2, kind: "rawCapture", frames: [
            shortBrakeFrame,
            .init(interface: "openport", messageID: 0x1ABCDE, isExtended: true, payload: [2, 3], receivedUptime: 50.000002)
        ], frameAdapterTimestamps: [UInt32.max - 1, UInt32.max])
        let rawDuringExchange = DiagnosticHelperEvent(id: 3, kind: "rawCapture", frames: [
            .init(interface: "openport", messageID: 0x321, payload: [], receivedUptime: 50.000005)
        ], frameAdapterTimestamps: [2])
        let sent = DiagnosticHelperEvent(id: 3, kind: "trace", operation: "tx", code: 0,
                                         bytes: [0, 0, 7, 0xE0, 1, 0x0C], uptimeMicroseconds: 50_000_003)
        let reply = DiagnosticHelperEvent(id: 3, kind: "reply", reply: .init(responseID: 0x7E8,
            payload: [0x41, 0x0C, 0, 0], receivedAt: Date(), adapterTimestampMicroseconds: 5), uptimeMicroseconds: 50_000_009)
        let body = try HelperProcessFixture.command(events: [opened()])
            + HelperProcessFixture.command(events: [rawIdle, .init(id: 2, kind: "canFrames", frames: [shortBrakeFrame])])
            + HelperProcessFixture.command(events: [sent, rawDuringExchange, reply])
            + "read_command\nexit 23\n"
        let fixture = try HelperProcessFixture(body: body, mixedCAN: true)
        defer { fixture.cleanup() }

        _ = try fixture.transport.open()
        let capture = try fixture.transport.startMixedCapture(at: fixture.directory.appendingPathComponent("sample"))
        #expect(try fixture.transport.readDashboardCAN() == [shortBrakeFrame])
        try capture.mark("Rear defogger on")
        _ = try fixture.transport.exchange([1, 0x0C], endpoint: .engine, timeout: 0.5)
        #expect(throws: DiagnosticTransportError.self) { try fixture.transport.readDashboardCAN() }

        let frames = try String(contentsOf: capture.framesURL, encoding: .utf8)
        let frameLines = frames.split(separator: "\n")
        #expect(frameLines.count == 3)
        #expect(frameLines[0].hasSuffix(" openport 0D3#01020304050607"))
        #expect(frameLines[1].hasSuffix(" openport 001ABCDE#0203"))
        #expect(frameLines[2].hasSuffix(" openport 321#"))
        let captureEvents = try Data(contentsOf: capture.eventsURL).split(separator: 0x0A).map {
            try JSONDecoder().decode(OpenPortCaptureEvent.self, from: Data($0))
        }
        #expect(captureEvents.map(\.kind) == ["started", "clock", "marker", "request", "clock", "response", "fault"])
        #expect(captureEvents[2].text == "Rear defogger on")
        #expect(captureEvents[3].payload == [1, 0x0C])
        #expect(captureEvents[3].requestID == captureEvents[5].requestID)
        #expect(captureEvents[5].adapterTimestampMicroseconds == 5)
        let clocks = captureEvents.filter { $0.kind == "clock" }
        let firstTime = try #require(clocks.first?.adapterTimeMicroseconds)
        let afterWrap = try #require(clocks.last?.adapterTimeMicroseconds)
        #expect(afterWrap - firstTime == 3)
        #expect(captureEvents[5].adapterTimeMicroseconds == afterWrap + 3)
        let commands = try fixture.capturedCommands()
        #expect(commands.map(\.operation) == ["openMixedCAN", "readCAN", "exchange", "readCAN"])
        #expect(commands.dropFirst().allSatisfy { $0.captureRaw == true })
        try fixture.transport.stopMixedCapture()
        let afterStop = try Data(contentsOf: capture.eventsURL)
        #expect(afterStop.split(separator: 0x0A).count == captureEvents.count)
    }

    @Test func mixedCaptureDoesNotReplaceAnExistingCompanion() throws {
        let body = try HelperProcessFixture.command(events: [opened()])
            + HelperProcessFixture.command(events: [.init(id: 2, kind: "closed")])
        let fixture = try HelperProcessFixture(body: body, mixedCAN: true)
        defer { fixture.cleanup() }
        _ = try fixture.transport.open()
        let stem = fixture.directory.appendingPathComponent("sample")
        let events = stem.appendingPathExtension("events.jsonl")
        try Data("original\n".utf8).write(to: events)
        #expect(throws: CocoaError.self) { try fixture.transport.startMixedCapture(at: stem) }
        #expect(try String(contentsOf: events, encoding: .utf8) == "original\n")
        #expect(!FileManager.default.fileExists(atPath: stem.appendingPathExtension("can.log").path))
        fixture.transport.close()
    }

    @Test func malformedJSONIsPreservedAsEvidenceAndFaultsTheSession() throws {
        let body = try HelperProcessFixture.command(events: [opened()])
            + "read_command\nprintf '%s\\n' 'this is not JSON'\nexec /bin/sleep 10\n"
        let fixture = try HelperProcessFixture(body: body)
        defer { fixture.cleanup() }
        _ = try fixture.transport.open()
        #expect(throws: DiagnosticTransportError.self) {
            try fixture.transport.exchange([1, 0x0C], endpoint: .engine, timeout: 0.1)
        }
        #expect(!fixture.transport.isOpen)
        let entries = try fixture.journalEntries()
        #expect(entries.contains { $0.direction == "helper" && $0.content == "this is not JSON" })
        #expect(entries.last?.direction == "fault")
    }

    @Test func wrongCommandIDSchemaVersionKindAndECUAddressAreRejected() throws {
        var wrongVersion = response()
        wrongVersion.schemaVersion = 2
        let invalidEvents = [response(id: 99), wrongVersion,
                             DiagnosticHelperEvent(id: 2, kind: "opened"),
                             response(responseID: 0x7AA), DiagnosticHelperEvent(id: 2, kind: "reply"),
                             DiagnosticHelperEvent(id: 2, kind: "preSendBacklog", operation: "exchange", code: -2),
                             DiagnosticHelperEvent(id: 2, kind: "preSendBacklog", operation: "open", code: -6)]
        for event in invalidEvents {
            let body = try HelperProcessFixture.command(events: [opened()])
                + HelperProcessFixture.command(events: [event]) + "exec /bin/sleep 10\n"
            let fixture = try HelperProcessFixture(body: body)
            defer { fixture.cleanup() }
            _ = try fixture.transport.open()
            #expect(throws: DiagnosticTransportError.self) {
                try fixture.transport.exchange([1, 0x0C], endpoint: .engine, timeout: 0.1)
            }
            #expect(!fixture.transport.isOpen)
            #expect(throws: DiagnosticTransportError.self) { try fixture.transport.open() }
            #expect(try fixture.capturedCommands().count == 2)
        }
    }

    @Test func normalClosePreservesCommandOrderTracesAndReplyTimestamps() throws {
        let trace = DiagnosticHelperEvent(id: 2, kind: "trace", operation: "PassThruReadMsgs",
                                          code: 0, bytes: [0, 0, 7, 0xE8, 0x41, 0x0C, 0x1A, 0xF8],
                                          adapterTimestampMicroseconds: 123_456)
        let body = try HelperProcessFixture.command(events: [opened()])
            + "printf '%s\\n' 'synthetic driver stderr' >&2\n"
            + HelperProcessFixture.command(events: [trace, response()])
            + HelperProcessFixture.command(events: [.init(id: 3, kind: "closed")])
        let fixture = try HelperProcessFixture(body: body)
        defer { fixture.cleanup() }
        let adapter = try fixture.transport.open()
        #expect(adapter.name == "Synthetic helper")
        let reply = try fixture.transport.exchange([1, 0x0C], endpoint: .engine, timeout: 0.5)
        #expect(reply.payload == [0x41, 0x0C, 0x1A, 0xF8])
        #expect(reply.receivedAt == Date(timeIntervalSince1970: 1_000))
        #expect(reply.adapterTimestampMicroseconds == 123_456)
        fixture.transport.close()
        #expect(!fixture.transport.isOpen)

        let commands = try fixture.capturedCommands()
        #expect(commands.map(\.operation) == ["open", "exchange", "close"])
        #expect(commands.map(\.id) == [1, 2, 3])
        #expect(commands.first?.libraryPath == fixture.libraryURL.path)
        let entries = try fixture.journalEntries()
        #expect(try fixture.journalCommands(entries).map(\.operation) == ["open", "exchange", "close"])
        let events = try entries.filter { $0.direction == "helper" }.map {
            try JSONDecoder().decode(DiagnosticHelperEvent.self, from: Data($0.content.utf8))
        }
        #expect(events.map(\.kind) == ["opened", "trace", "reply", "closed"])
        #expect(events.first { $0.kind == "trace" }?.bytes == trace.bytes)
        #expect(entries.contains { $0.direction == "stderr" && $0.content.contains("synthetic driver stderr") })
        #expect(!entries.contains { $0.direction == "fault" })
    }

    @Test func normalReplyDrainsTheLast12KiBStderrBurstBeforeReturning() throws {
        let burst = "stderr-burst-start\n" + String(repeating: "A", count: 12 * 1024) + "\nstderr-burst-end\n"
        let body = try HelperProcessFixture.command(events: [opened()])
            + HelperProcessFixture.stderr(burst)
            + HelperProcessFixture.command(events: [response()])
            + HelperProcessFixture.command(events: [.init(id: 3, kind: "closed")])
        let fixture = try HelperProcessFixture(body: body)
        defer { fixture.cleanup() }
        _ = try fixture.transport.open()
        _ = try fixture.transport.exchange([1, 0x0C], endpoint: .engine, timeout: 0.5)
        // Check before close: completion itself must retain the full burst.
        let captured = try fixture.journalEntries().filter { $0.direction == "stderr" }.map(\.content).joined()
        #expect(captured == burst)
        fixture.transport.close()
    }

    @Test func closeHangIsBoundedAndRecordsItsFault() throws {
        let body = try HelperProcessFixture.command(events: [opened()]) + "read_command\nexec /bin/sleep 10\n"
        let fixture = try HelperProcessFixture(body: body)
        defer { fixture.cleanup() }
        _ = try fixture.transport.open()
        let started = ProcessInfo.processInfo.systemUptime
        fixture.transport.close()
        #expect(ProcessInfo.processInfo.systemUptime - started < 4)
        #expect(!fixture.transport.isOpen)
        #expect(try fixture.capturedCommands().map(\.operation) == ["open", "close"])
        #expect(try fixture.journalEntries().last?.direction == "fault")
    }

    @Test func stderrFloodCannotPreventTheExchangeDeadline() throws {
        let body = try HelperProcessFixture.command(events: [opened()])
            + "read_command\nwhile :; do printf '%s\\n' 'synthetic stderr flood' >&2; done\n"
        let fixture = try HelperProcessFixture(body: body)
        defer { fixture.cleanup() }
        _ = try fixture.transport.open()
        let started = ProcessInfo.processInfo.systemUptime
        #expect(throws: DiagnosticTransportError.timeout("exchange")) {
            try fixture.transport.exchange([1, 0x0C], endpoint: .engine, timeout: 0.05)
        }
        #expect(ProcessInfo.processInfo.systemUptime - started < 3)
        #expect(!fixture.transport.isOpen)
        let entries = try fixture.journalEntries()
        #expect(entries.contains { $0.direction == "stderr" })
        #expect(entries.last?.direction == "fault")
    }

    @Test func allServiceBytesAndThe4095ByteBoundaryReachTheHelperUnchanged() throws {
        var body = try HelperProcessFixture.command(events: [opened()])
        for service in 0...255 {
            body += try HelperProcessFixture.command(events: [response(id: UInt64(service + 2), payload: [0xEA, UInt8(service)])])
        }
        body += try HelperProcessFixture.command(events: [.init(id: 258, kind: "closed")])
        let fixture = try HelperProcessFixture(body: body)
        defer { fixture.cleanup() }
        _ = try fixture.transport.open()
        #expect(throws: DiagnosticTransportError.self) {
            try fixture.transport.exchange(Array(repeating: 1, count: 4096), endpoint: .engine, timeout: 0.5)
        }
        #expect(fixture.transport.isOpen)
        for service in 0...255 {
            let payload = [UInt8(service)] + (service == 255 ? Array(repeating: UInt8(0xAA), count: 4094) : [])
            let reply = try fixture.transport.exchange(payload, endpoint: .engine, timeout: 0.5)
            #expect(reply.payload == [0xEA, UInt8(service)])
        }
        fixture.transport.close()
        let exchanges = try fixture.capturedCommands().filter { $0.operation == "exchange" }
        #expect(exchanges.count == 256)
        #expect(exchanges.compactMap { $0.payload?.first } == (0...255).map(UInt8.init))
        #expect(exchanges.last?.payload == [0xFF] + Array(repeating: UInt8(0xAA), count: 4094))
        #expect(exchanges.allSatisfy { $0.endpoint == .engine })
    }

    @Test func nativePollingPublishesFreshIndividualMeasurementsAndStopsOnFirstFault() async throws {
        let events: [DiagnosticHelperEvent] = [
            opened(),
            response(id: 2, payload: [0x41, 0, 0x08, 0x10, 0, 0]), // PIDs 05 and 0C only.
            response(id: 3, payload: [0x7F, 0x09, 0x31]),
            response(id: 4, payload: [0x41, 0x05, 123], time: 1_001),
            response(id: 5, payload: [0x41, 0x0C, 0x1A, 0xF8], time: 1_002),
            .init(id: 6, kind: "error", operation: "exchange", code: -2, detail: "Synthetic poll fault")
        ]
        var body = ""
        for event in events { body += try HelperProcessFixture.command(events: [event]) }
        body += "exec /bin/sleep 10\n"
        let fixture = try HelperProcessFixture(body: body)
        defer { fixture.cleanup() }
        let client = DiagnosticOBDClient(transport: fixture.transport, minimumRequestInterval: 0)
        let session = OBDSession(client: client)
        defer { session.close() }
        let info = try await session.connect()
        #expect(info.supportedPIDs == [0x05, 0x0C])
        let parameters = OBDParameters.parameters(supported: info.supportedPIDs)
        let all = Dictionary(uniqueKeysWithValues: parameters.map { ($0.id, $0) })
        let items = parameters.map { PollItem(parameter: $0, conversion: $0.conversions[0]) }
        let observed = NativePollingObservation()
        session.startPolling(items: items, allParameters: all,
                             onSample: { observed.add($0) }, onError: { observed.fail($0, fatal: $1) })
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while observed.errors.isEmpty && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(observed.errors == [true])
        #expect(observed.samples.count == 2)
        if observed.samples.count == 2 {
            #expect(observed.samples[0].values == ["OBD05": 83])
            #expect(observed.samples[1].values == ["OBD0C": 1726])
            #expect(observed.samples[0].measurementTimes == ["OBD05": Date(timeIntervalSince1970: 1_001)])
            #expect(observed.samples[1].measurementTimes == ["OBD0C": Date(timeIntervalSince1970: 1_002)])
        }
        try await Task.sleep(for: .milliseconds(250))
        #expect(try fixture.capturedCommands().count == 6)
        #expect(!fixture.transport.isOpen)
        session.close()
        _ = try await session.run { _ in true } // Drain the serialized close before fixture cleanup.
    }

    @Test func savedLegacyExtendedSelectionIsRejectedBeforeNativeIO() async throws {
        let fixture = try HelperProcessFixture(body: "exit 25\n")
        defer { fixture.cleanup() }
        let client = DiagnosticOBDClient(transport: fixture.transport, minimumRequestInterval: 0)
        let session = OBDSession(client: client)
        defer { session.close() }
        let pid = try #require(ExtendedParameters.catalog.first)
        let parameter = ExtendedParameters.definition(for: pid)
        let observed = NativePollingObservation()
        session.startPolling(items: [PollItem(parameter: parameter, conversion: parameter.conversions[0])],
                             allParameters: [parameter.id: parameter],
                             onSample: { observed.add($0) }, onError: { observed.fail($0, fatal: $1) })
        _ = try await session.run { _ in true }
        #expect(observed.errors == [false])
        #expect(observed.samples.isEmpty)
        #expect(!fixture.transport.isOpen)
        #expect(!FileManager.default.fileExists(atPath: fixture.captureURL.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.journalURL.path))
        session.close()
        _ = try await session.run { _ in true }
    }

    enum FactoryGroupResult: CaseIterable {
        case accepted, declined, disabled
    }

    @Test(arguments: FactoryGroupResult.allCases)
    func pollingGroupsQualifiedFactoryReadsOrReturnsToSingles(_ result: FactoryGroupResult) async throws {
        let alternator = SSM4FactoryRead.chargingFixture(0x10B2)
        let battery = SSM4FactoryRead.chargingFixture(0x1321)
        let reads = [alternator, battery]
        let items = reads.map { PollItem(parameter: $0.loggerParameter, conversion: $0.loggerParameter.conversions[0]) }
        let groupReply: [UInt8] = result == .declined
            ? [0x7F, 0x22, 0x31] : [0x62, 0x10, 0xB2, 0x32, 0x13, 0x21, 0x32, 0xC8]
        var body = try HelperProcessFixture.command(events: [opened()])
        var nextID: UInt64 = 2
        if result != .disabled {
            body += try HelperProcessFixture.command(events: [.init(id: nextID, kind: "voltage", millivolts: 12_456)])
            body += try HelperProcessFixture.command(events: [response(id: nextID + 1, payload: groupReply)])
            nextID += 2
        }
        if result != .accepted {
            body += try HelperProcessFixture.command(events: [.init(id: nextID, kind: "voltage", millivolts: 12_456)])
            body += try HelperProcessFixture.command(events: [response(id: nextID + 1, payload: [0x62, 0x10, 0xB2, 0x32])])
            body += try HelperProcessFixture.command(events: [.init(id: nextID + 2, kind: "voltage", millivolts: 12_456)])
            body += try HelperProcessFixture.command(events: [response(id: nextID + 3, payload: [0x62, 0x13, 0x21, 0x32, 0xC8])])
            nextID += 4
        }
        body += try HelperProcessFixture.command(events: [.init(id: nextID, kind: "closed")])
        let fixture = try HelperProcessFixture(body: body)
        defer { fixture.cleanup() }
        let session = OBDSession(client: DiagnosticOBDClient(transport: fixture.transport, minimumRequestInterval: 0))
        _ = try await session.run { try $0.start() }
        let observed = NativePollingObservation()
        session.startPolling(items: items, allParameters: [:], factoryReads: reads,
                             groupFactoryReads: result != .disabled,
                             onSample: { observed.add($0) }, onError: { observed.fail($0, fatal: $1) })
        let expected = result == .accepted ? 1 : 2
        let deadline = ProcessInfo.processInfo.systemUptime + 1.5
        while observed.samples.count < expected && observed.errors.isEmpty && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        session.close()
        _ = try await session.run { _ in true }

        #expect(observed.errors.isEmpty)
        let groupedRequest: [UInt8] = [0x22, 0x10, 0xB2, 0x13, 0x21]
        let singleRequests = [alternator.definition.request, battery.definition.request]
        let payloads = try fixture.capturedCommands().compactMap(\.payload)
        switch result {
        case .accepted:
            #expect(payloads == [groupedRequest])
            let sample = try #require(observed.samples.first)
            #expect(observed.samples.count == 1)
            #expect(sample.values == [alternator.id: 50, battery.id: 13])
            #expect(sample.measurementTimes == [alternator.id: sample.time, battery.id: sample.time])
        case .declined, .disabled:
            #expect(payloads == (result == .declined ? [groupedRequest] + singleRequests : singleRequests))
            #expect(observed.samples.map(\.values) == [[alternator.id: 50], [battery.id: 13]])
        }
    }

    @Test(arguments: [UInt8(0x50), UInt8(0xFF)])
    func factoryChannelSharesStandardPollingAndWritesSparseCSV(rawTemperature: UInt8) async throws {
        let endpoint = DiagnosticEndpoint(requestID: 0x7E1, responseID: 0x7E9)
        let read = SSM4FactoryRead(endpoint: endpoint, definition: .init(
            id: "fixture.atf", name: "ATF Temperature", protocolName: "fixture", requestAddress: endpoint.requestID,
            responseAddress: endpoint.responseID, request: [0x22, 0x10, 0xD2], responsePrefix: [0x62, 0x10, 0xD2],
            signals: [.init(id: "atf", name: "ATF Temperature", bitWidth: 8, scaling: .init(offset: -50), unit: "°C",
                            nullBounds: .init(atOrAbove: 205))],
            exactDataLength: 1, provenance: [.init(sourceURL: "fixture://synthetic", license: "test", attribution: "test")]))
        let body = try HelperProcessFixture.command(events: [opened()])
            + HelperProcessFixture.command(events: [response(payload: [0x41, 0x05, 0x78])])
            + HelperProcessFixture.command(events: [.init(id: 3, kind: "voltage", millivolts: 12_456)])
            + HelperProcessFixture.command(events: [response(id: 4, responseID: 0x7E9,
                                                           payload: [0x62, 0x10, 0xD2, rawTemperature])])
            + HelperProcessFixture.command(events: [.init(id: 5, kind: "closed")])
        let fixture = try HelperProcessFixture(body: body)
        defer { fixture.cleanup() }
        let client = DiagnosticOBDClient(transport: fixture.transport, minimumRequestInterval: 0)
        let session = OBDSession(client: client)
        _ = try await session.run { try $0.start() }
        let coolant = try #require(OBDParameters.allParameters.first { $0.id == "OBD05" })
        let parameters = [coolant, read.loggerParameter]
        let items = parameters.map { PollItem(parameter: $0, conversion: $0.conversions[0]) }
        let observed = NativePollingObservation()
        session.startPolling(items: items, allParameters: [:], factoryReads: [read],
                             onSample: { observed.add($0) }, onError: { observed.fail($0, fatal: $1) })
        let deadline = ProcessInfo.processInfo.systemUptime + 1.5
        while observed.samples.count < 2 && observed.errors.isEmpty && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        session.close()
        _ = try await session.run { _ in true }
        #expect(observed.errors.isEmpty)
        let expectedFactoryValue: [String: Double] = rawTemperature == 0xFF ? [:] : [read.id: 30]
        #expect(observed.samples.map(\.values) == [["OBD05": 80], expectedFactoryValue])
        #expect(observed.samples.last?.measurementTimes[read.id] == Date(timeIntervalSince1970: 1_000))
        let commands = try fixture.capturedCommands()
        #expect(commands.map(\.operation) == ["open", "exchange", "identificationVoltage", "exchange", "close"])
        #expect(commands.compactMap(\.payload) == [[0x01, 0x05], [0x22, 0x10, 0xD2]])
        #expect(commands.first { $0.payload == [0x22, 0x10, 0xD2] }?.endpoint == endpoint)

        let url = fixture.directory.appendingPathComponent("mixed.csv")
        let writer = try CSVLogWriter(url: url, columns: items.map {
            .init(id: $0.parameter.id, title: $0.parameter.name, conversion: $0.conversion)
        })
        for (index, sample) in observed.samples.enumerated() {
            writer.append(time: Date(timeIntervalSince1970: Double(index)), values: sample.values)
        }
        writer.close()
        let csv = try String(contentsOf: url, encoding: .utf8)
        let factoryColumn = rawTemperature == 0xFF ? "" : "30"
        #expect(csv.contains("ATF Temperature (°C)\r\n0,80,\r\n1000,,\(factoryColumn)\r\n"))
    }
}

struct HelperProcessFixture {
    let directory: URL
    let libraryURL: URL
    let captureURL: URL
    let journalURL: URL
    let transport: J2534DiagnosticTransport

    init(body: String, startupTimeout: TimeInterval = 2, exclusiveDeviceKey: String? = nil, mixedCAN: Bool = false) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("subiescope-helper-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        libraryURL = directory.appendingPathComponent("unused driver's library.dylib")
        captureURL = directory.appendingPathComponent("commands.jsonl")
        journalURL = directory.appendingPathComponent("journal.jsonl")
        let scriptURL = directory.appendingPathComponent("helper.sh")
        let script = """
        set -eu
        read_command() {
            IFS= read -r command || exit 24
            printf '%s\\n' "$command" >> \(Self.quote(captureURL.path))
        }
        \(body)
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        transport = J2534DiagnosticTransport(configuration: .init(
            helperURL: URL(fileURLWithPath: "/bin/sh"), libraryURL: libraryURL, journalURL: journalURL,
            startupTimeout: startupTimeout, helperArguments: [scriptURL.path], exclusiveDeviceKey: exclusiveDeviceKey,
            mixedCAN: mixedCAN))
    }

    static func command(events: [DiagnosticHelperEvent]) throws -> String {
        var result = "read_command\n"
        for event in events {
            let json = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
            result += "printf '%s\\n' \(quote(json))\n"
        }
        return result
    }

    static func stderr(_ text: String) -> String { "printf '%s' \(quote(text)) >&2\n" }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    func capturedCommands() throws -> [DiagnosticHelperCommand] {
        let data = try Data(contentsOf: captureURL)
        return try data.split(separator: 0x0A).map { try JSONDecoder().decode(DiagnosticHelperCommand.self, from: Data($0)) }
    }

    fileprivate func journalEntries() throws -> [HelperJournalEntry] {
        let data = try Data(contentsOf: journalURL)
        return try data.split(separator: 0x0A).map { try JSONDecoder().decode(HelperJournalEntry.self, from: Data($0)) }
    }

    fileprivate func journalCommands(_ entries: [HelperJournalEntry]) throws -> [DiagnosticHelperCommand] {
        try entries.filter { $0.direction == "command" }.map {
            try JSONDecoder().decode(DiagnosticHelperCommand.self, from: Data($0.content.utf8))
        }
    }

    func cleanup() {
        transport.close()
        try? FileManager.default.removeItem(at: directory)
    }
}

private struct HelperJournalEntry: Decodable {
    let time: Date
    let direction: String
    let content: String
}

private final class NativePollingObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedSamples: [Sample] = []
    private var recordedErrors: [Bool] = []
    var samples: [Sample] { lock.lock(); defer { lock.unlock() }; return recordedSamples }
    var errors: [Bool] { lock.lock(); defer { lock.unlock() }; return recordedErrors }
    func add(_ sample: Sample) { lock.lock(); defer { lock.unlock() }; recordedSamples.append(sample) }
    func fail(_ error: Error, fatal: Bool) { lock.lock(); defer { lock.unlock() }; recordedErrors.append(fatal) }
}

#endif
