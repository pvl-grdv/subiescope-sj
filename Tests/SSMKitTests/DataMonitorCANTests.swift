import Foundation
import Testing
@testable import SSMKit

@Suite("Data Monitor · recorded CAN and factory reads")
struct DataMonitorCANTests {
    private let frames = """
    (10.000000) openport 368#0000005000000000
    (10.020000) openport 368#0000005200000000
    (10.010000) openport 368#0000005100000000
    (10.050000) openport 368#0000005500000000

    """
    private let journal = """
    {"schemaVersion":1,"kind":"started"}
    {"schemaVersion":1,"kind":"clock","uptimeMicroseconds":2000,"adapterTimeMicroseconds":10000000}
    {"schemaVersion":1,"kind":"read-set-result","readSetStatus":"identified","ecuFamily":"12022","txID":2017,"rxID":2025}
    {"schemaVersion":1,"kind":"read-set-result","readSetStatus":"read","ecuFamily":"12022","txID":2017,"rxID":2025,"diagnosticIdentifier":4306,"adapterTimeMicroseconds":10050012,"payload":[98,16,210,86]}
    {"schemaVersion":1,"kind":"read-set-result","readSetStatus":"unsupported","ecuFamily":"12022","text":"NRC 31"}
    {"schemaVersion":1,"kind":"fault","text":"Simulated interruption"}
    {"schemaVersion":1,"kind":"stopped"}

    """

    private func trip(_ events: String?, bus: String = "openport") throws -> MonitorRecording {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("test.can.log")
        let data = Data(frames.replacingOccurrences(of: "openport", with: bus).utf8)
        try data.write(to: url)
        try events?.write(to: folder.appendingPathComponent("test.events.jsonl"), atomically: false, encoding: .utf8)
        let route = DiagnosticEndpoint(requestID: 0x7E1, responseID: 0x7E9)
        let read = SSM4FactoryRead(endpoint: route, definition: .init(
            id: "fixture.atf", name: "ATF", protocolName: "fixture", requestAddress: route.requestID,
            responseAddress: route.responseID, request: [0x22, 0x10, 0xD2], responsePrefix: [0x62, 0x10, 0xD2],
            signals: [.init(id: "atf", name: "ATF", bitWidth: 8, scaling: .init(offset: -50), unit: "°C")],
            exactDataLength: 1, provenance: [.init(sourceURL: "fixture://synthetic", license: "test", attribution: "test")]))
        let set = ForesterSJReadSet(family: "12022", title: "Fixture", target: .init(endpoint: route, candidates: []),
                                    reads: [read], ecuIndex: 0)
        let trip = try MonitorRecording.can(url, readSets: [set], limits: .init(maximumFrames: 2))
        #expect(try Data(contentsOf: url) == data)
        return trip
    }

    @Test func keepsEveryWindowAndOrdersMeasurementsOnOneClock() throws {
        let result = try trip(nil)
        let line = try #require(result.channels.first { $0.channel.name == "CVTF_Temp" })
        #expect(result.rows == 4)
        #expect(line.points.map(\.value) == [30,31,32,35])
        #expect(line.points.map(\.line) == [1,3,2,4])
        #expect(result.pairs.isEmpty)
    }

    @Test func measuredReplyCanFollowLastFrameAndKeepsRefusalAndFault() throws {
        let result = try trip(journal)
        let pair = try #require(result.pairs.first)
        #expect(result.duration > 0.05)
        #expect(pair.diagnostic.line == 4)
        #expect(pair.broadcast.line == 4)
        #expect(pair.offsetMicroseconds == -12)
        #expect(pair.diagnosticMinusCAN == 1)
        #expect(result.rejected.map(\.text) == ["NRC 31"])
        #expect(result.warnings == ["Simulated interruption"])
    }

    @Test func refusesAmbiguousTimeAddressAndUnrelatedInterfaces() throws {
        let noTime = journal.replacingOccurrences(of: "\"adapterTimeMicroseconds\":10050012", with: "\"uptimeMicroseconds\":2001")
        let wrongAddress = journal.replacingOccurrences(of: "\"rxID\":2025", with: "\"rxID\":2026")
        let delayed = journal.replacingOccurrences(of: "10050012", with: "10200000")
        for invalid in [noTime, wrongAddress, delayed] { #expect(try trip(invalid).pairs.isEmpty) }
        #expect(try trip(journal, bus: "can1").pairs.isEmpty)
        #expect(throws: MonitorError.self) { try trip(journal.replacingOccurrences(of: "10000000", with: "70000000")) }
    }
}
