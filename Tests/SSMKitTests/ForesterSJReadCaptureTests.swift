import Foundation
import Testing
@testable import SSMKit

@Suite("Forester module capture")
struct ForesterSJReadCaptureTests {
    @Test func wheelGateRequiresFreshStandardFramesAndLatchesMotionDuringRead() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let capture = try OpenPortMixedCapture(baseURL: directory.appendingPathComponent("capture"))
        let now = capture.startUptime
        func appendWheel(at time: TimeInterval, bytes: [UInt8], isExtended: Bool = false) throws {
            try capture.appendBatch([.init(interface: "openport", messageID: 0x0D4, isExtended: isExtended,
                                            payload: bytes, receivedUptime: time)], timestamps: [100])
        }
        let zero = [UInt8](repeating: 0, count: 8)
        #expect(capture.wheelState(since: now, now: now) == .unavailable)
        try appendWheel(at: now + 0.01, bytes: zero, isExtended: true)
        #expect(capture.wheelState(since: now, now: now + 0.02) == .unavailable)
        try appendWheel(at: now + 0.03, bytes: zero)
        #expect(capture.wheelState(since: now, now: now + 0.04) == .stationary)
        #expect(capture.wheelState(since: now + 0.04, now: now + 0.05) == .unavailable)
        #expect(capture.wheelState(since: now, now: now + 0.60) == .unavailable)
        try appendWheel(at: now + 0.07, bytes: [1, 0, 0, 0, 0, 0, 0, 0])
        try appendWheel(at: now + 0.08, bytes: zero)
        #expect(capture.wheelState(since: now, now: now + 0.09) == .moving)
        #expect(capture.wheelState(since: now + 0.075, now: now + 0.09) == .stationary)
        try appendWheel(at: now + 0.1, bytes: Array(zero.dropLast()))
        #expect(capture.wheelState(since: now + 0.075, now: now + 0.11) == .unavailable)
        try capture.finish()
        #expect(capture.wheelState(since: now, now: now + 0.12) == .closed)
    }
}

#if os(macOS)
extension ForesterSJReadCaptureTests {
    @Test(arguments: ["complete", "motion", "wrong-identity", "cancel"])
    func nativeRecordingPreservesRepliesAndStopsBeforeUnqualifiedReads(_ scenario: String) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("helper.py")
        try mockHelper.write(to: script, atomically: true, encoding: .utf8)
        let transport = J2534DiagnosticTransport(configuration: .init(
            helperURL: URL(fileURLWithPath: "/usr/bin/python3"), libraryURL: directory.appendingPathComponent("unused"),
            journalURL: directory.appendingPathComponent("helper.jsonl"), helperArguments: [script.path, scenario],
            exclusiveDeviceKey: nil, mixedCAN: true))
        let client = DiagnosticOBDClient(transport: transport, minimumRequestInterval: 0)
        defer { client.close() }
        try client.start()
        let capture = try transport.startMixedCapture(at: directory.appendingPathComponent("combined"))
        let cancellation = ForesterSJReadCapture.Cancellation()
        var results: [ForesterSJReadCapture.Result] = []

        func run() throws {
            try ForesterSJReadCapture.run(sets: [syntheticSet()], client: client, capture: capture,
                                          matchesVIN: { $0 == "TEST" }, knownVIN: "TEST", cancellation: cancellation) {
                results.append($0)
                if scenario == "cancel", $0.status == "read" { cancellation.cancel() }
            }
        }

        let expectedStatuses: [String]
        let expectedRequests: [[UInt8]]
        switch scenario {
        case "motion":
            #expect(throws: DiagnosticTransportError.unavailable("Wheel movement detected. Module recording stopped.")) {
                try run()
            }
            expectedStatuses = ["identified", "read"]
            expectedRequests = [[0x22, 0xF1, 0], [0x22, 0x10, 0x21]]
        case "cancel":
            #expect(throws: CancellationError.self) { try run() }
            expectedStatuses = ["identified", "read"]
            expectedRequests = [[0x22, 0xF1, 0], [0x22, 0x10, 0x21]]
        case "wrong-identity":
            try run()
            expectedStatuses = ["skipped"]
            expectedRequests = [[0x22, 0xF1, 0]]
        default:
            try run()
            expectedStatuses = ["identified", "read", "unsupported"]
            expectedRequests = [[0x22, 0xF1, 0], [0x22, 0x10, 0x21], [0x22, 0x10, 0x22]]
        }
        try transport.stopMixedCapture()
        #expect(results.map(\.status) == expectedStatuses)
        let raw = try String(contentsOf: capture.framesURL, encoding: .utf8)
        #expect(raw.contains("0D4#"))
        #expect(raw.contains("555#AB"))
        let events = try Data(contentsOf: capture.eventsURL).split(separator: 0x0A).map {
            try JSONDecoder().decode(OpenPortCaptureEvent.self, from: Data($0))
        }
        #expect(events.filter { $0.kind == "request" }.compactMap(\.payload) == expectedRequests)
        #expect(events.filter { $0.kind == "read-set-result" }.compactMap(\.readSetStatus) == expectedStatuses)
        let saved = try CANSessionSummary.eventPage(from: capture.eventsURL, offset: 0, filter: .moduleResults(family: nil))
        #expect(saved.events.compactMap(\.readSetTitle) == results.map(\.title))
        #expect(events.filter { $0.kind == "response" }.count == expectedRequests.count)
        #expect(events.filter { $0.kind == "response" }.allSatisfy { $0.adapterTimeMicroseconds != nil })
        #expect(events.last?.kind == "stopped")
        if scenario == "complete" {
            #expect(events.contains { $0.diagnosticIdentifier == 0x1022 && $0.payload == [0x7F, 0x22, 0x31] })
        }
    }

    private func syntheticSet() -> ForesterSJReadSet {
        let endpoint = DiagnosticEndpoint(requestID: 0x753, responseID: 0x75B)
        let target = SSM4IdentificationTarget(endpoint: endpoint, candidates: [
            .init(index: 0, parameters: "fixture.xml", codes: nil,
                  patterns: [.init(mask: [255, 255, 255], value: [0xAA, 0xBB, 0xCC])])
        ])
        let reads = [UInt8(0x21), 0x22].map { low in
            let name = "Fixture \(low)"
            let definition = DiagnosticCommandDefinition(
                id: name, name: name, protocolName: "subaru-fhican-on-isotp",
                requestAddress: endpoint.requestID, responseAddress: endpoint.responseID,
                request: [0x22, 0x10, low], responsePrefix: [0x62, 0x10, low],
                signals: [.init(id: "value", name: "Value", bitWidth: 8)], exactDataLength: 1,
                provenance: [.init(sourceURL: "test://read-set", license: "fixture", attribution: "Test")],
                applicability: .init(), verification: .init(notes: "Synthetic fixture"))
            return SSM4FactoryRead(endpoint: endpoint, definition: definition)
        }
        return .init(family: "99999", title: "Synthetic", target: target, reads: reads, ecuIndex: 0)
    }

    private var mockHelper: String {
        """
        import json
        import sys
        import time

        scenario = sys.argv[1]
        ticks = 100

        def send(kind, **fields):
            print(json.dumps(dict(schemaVersion=1, kind=kind, id=command['id'], **fields)), flush=True)

        def raw(moving=False):
            global ticks
            uptime = time.clock_gettime(time.CLOCK_UPTIME_RAW)
            wheel = dict(interface='openport', messageID=0x0D4, isExtended=False,
                         payload=[int(moving)] + [0]*7, receivedUptime=uptime)
            other = dict(interface='openport', messageID=0x555, isExtended=False,
                         payload=[0xAB], receivedUptime=uptime)
            ticks += 2
            send('rawCapture', frames=[wheel, other], frameAdapterTimestamps=[ticks-1, ticks])

        def reply(payload):
            send('trace', operation='tx', code=0)
            send('reply', reply=dict(responseID=command['endpoint']['responseID'], payload=payload,
                 receivedAt=time.time()-978307200, adapterTimestampMicroseconds=ticks))

        for line in sys.stdin:
            command = json.loads(line)
            operation = command['operation']
            if operation == 'openMixedCAN':
                send('opened', adapter=dict(name='Fixture', version='1', voltage=12.6))
            elif operation == 'readCAN':
                raw()
                send('canFrames', frames=[])
            elif operation == 'identificationVoltage':
                send('voltage', millivolts=12600)
            elif operation == 'identifySSM4':
                high = 0xDD if scenario == 'wrong-identity' else 0xAA
                reply([0x62, 0xF1, 0, high, 0xBB, 0xCC])
            elif operation == 'exchange':
                if command['payload'][-1] == 0x21:
                    raw(moving=(scenario == 'motion'))
                    reply([0x62, 0x10, 0x21, 42])
                else:
                    reply([0x7F, 0x22, 0x31])
            elif operation == 'close':
                send('closed')
                break
        """
    }
}
#endif
