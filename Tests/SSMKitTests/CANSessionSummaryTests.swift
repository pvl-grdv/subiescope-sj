import Foundation
import Testing
@testable import SSMKit

struct CANSessionSummaryTests {
    @Test func inspectsTheWholeSessionFromEitherSibling() throws {
        let (folder, can, events) = try fixture(events: """
        {"schemaVersion":1,"kind":"started","uptimeMicroseconds":1}
        {"schemaVersion":1,"kind":"clock","frameLine":1,"uptimeMicroseconds":2}
        {"schemaVersion":1,"kind":"request","requestID":12,"uptimeMicroseconds":3}
        {"schemaVersion":1,"kind":"marker","text":"Example","uptimeMicroseconds":4}
        {"schemaVersion":1,"kind":"response","requestID":12,"uptimeMicroseconds":5}
        {"schemaVersion":1,"kind":"stopped","uptimeMicroseconds":6}
        """)
        defer { try? FileManager.default.removeItem(at: folder) }
        let summary = try CANSessionSummary.load(from: can)
        #expect(summary == (try CANSessionSummary.load(from: events)))
        #expect(summary.frameCount == 2)
        #expect(summary.eventCounts == ["started": 1, "clock": 1, "request": 1, "marker": 1, "response": 1, "stopped": 1])
        #expect(summary.state == .complete)
    }

    @Test func keepsCompleteEventsBeforeAnInterruptedWrite() throws {
        let (folder, can, _) = try fixture(events: """
        {"schemaVersion":1,"kind":"started"}
        {"schemaVersion":1,"kind":"request"}
        {"schemaVersion":1,"kind":"fault","text":"Supply falling"}
        {"schemaVersion":1,"kind":"stop
        """)
        defer { try? FileManager.default.removeItem(at: folder) }
        let summary = try CANSessionSummary.load(from: can)
        #expect(summary.state == .faulted)
        #expect(summary.faultMessage == "Supply falling")
        let filtered = try CANSessionSummary.eventPage(from: can, offset: 0, filter: .moduleResults(family: nil))
        #expect(filtered.recordingWarning == summary.faultMessage)
        #expect(summary.incompleteLastEvent)
        #expect(summary.eventCounts["request"] == 1)
        #expect(summary.eventCounts["stopped"] == nil)
    }

    @Test func closedFilesDoNotImplyAFinishedModulePass() throws {
        let (folder, can, events) = try fixture(events: """
        {"schemaVersion":1,"kind":"started"}
        {"schemaVersion":1,"kind":"marker","text":"Module read sets: A"}
        {"schemaVersion":1,"kind":"read-set-result","ecuFamily":"A","readSetStatus":"identified"}
        {"schemaVersion":1,"kind":"marker","text":"Module read sets stopped: Cancelled"}
        {"schemaVersion":1,"kind":"stopped"}
        """)
        defer { try? FileManager.default.removeItem(at: folder) }
        let summary = try CANSessionSummary.load(from: events)
        #expect(summary.state == .interrupted)
        #expect(summary.readStatusCounts == ["identified": 1])
        #expect(summary.faultMessage == nil)
        let page = try CANSessionSummary.eventPage(from: can, offset: 0, filter: .moduleResults(family: nil))
        #expect(page.recordingWarning == "Module read sets stopped: Cancelled")
        #expect(summary.readSetWarning == page.recordingWarning)
    }

    @Test func aMissingFinishMarkerSurvivesTheNormalStopEvent() throws {
        let (folder, can, events) = try fixture(events: """
        {"schemaVersion":1,"kind":"started"}
        {"schemaVersion":1,"kind":"marker","text":"Module read sets: A"}
        {"schemaVersion":1,"kind":"stopped"}
        """)
        defer { try? FileManager.default.removeItem(at: folder) }
        let summary = try CANSessionSummary.load(from: can)
        let page = try CANSessionSummary.eventPage(from: events, offset: 0, filter: .moduleResults(family: nil))
        #expect(summary.state == .interrupted)
        #expect(summary.readSetWarning != nil)
        #expect(summary.readSetWarning == page.recordingWarning)
    }

    @Test func reportsARecordingWithNoTerminalEvent() throws {
        let (folder, can, events) = try fixture(events: "{\"schemaVersion\":1,\"kind\":\"started\"}\n")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.removeItem(at: can)
        let summary = try CANSessionSummary.load(from: events)
        #expect(summary.frameCount == nil)
        #expect(summary.state == .unterminated)
        #expect(!summary.incompleteLastEvent)
    }

    @Test func rejectsMalformedMiddleRecordsAndUnsupportedVersions() throws {
        let (folder, _, events) = try fixture(events: "broken\n{\"schemaVersion\":1,\"kind\":\"stopped\"}\n")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(throws: CANSessionSummary.LoadError.invalidEvent(line: 1)) {
            try CANSessionSummary.load(from: events)
        }
        try Data("{\"schemaVersion\":2,\"kind\":\"started\"}".utf8).write(to: events)
        #expect(throws: CANSessionSummary.LoadError.unsupportedVersion(2)) {
            try CANSessionSummary.load(from: events)
        }
    }

    @Test func pagesEventsAndUsesClockAnchorsWithoutInventingResponseTimes() throws {
        let (folder, can, _) = try fixture(events: """
        {"schemaVersion":1,"kind":"started","uptimeMicroseconds":1000}
        {"schemaVersion":1,"kind":"clock","uptimeMicroseconds":1100,"adapterTimeMicroseconds":4000000}
        {"schemaVersion":1,"kind":"marker","uptimeMicroseconds":1300,"text":"Example"}
        {"schemaVersion":1,"kind":"response","uptimeMicroseconds":1900,"adapterTimeMicroseconds":4000202,"txID":2016,"rxID":2024,"payload":[65,12,0,0]}
        {"schemaVersion":1,"kind":"marker","uptimeMicroseconds":5000000,"text":"Later"}
        """)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try CANSessionSummary.eventPage(from: can, offset: 0, limit: 2)
        #expect(first.events.map(\.kind) == ["started", "marker"])
        #expect(first.events.last?.adapterTimeMicroseconds == 4000200)
        #expect(first.events.last?.estimatedAdapterTime == true)
        #expect(first.hasNext)

        let second = try CANSessionSummary.eventPage(from: can, offset: 2, limit: 2)
        #expect(second.events.map(\.kind) == ["response", "marker"])
        #expect(second.events.first?.adapterTimeMicroseconds == 4000202)
        #expect(second.events.first?.estimatedAdapterTime == false)
        #expect(second.events.last?.adapterTimeMicroseconds == nil)
        #expect(!second.hasNext)
    }

    @Test func modulePagesFilterBeforePagingAndRetainOriginalEvidence() throws {
        let (folder, can, events) = try fixture(events: """
        {"schemaVersion":1,"kind":"started","uptimeMicroseconds":100}
        {"schemaVersion":1,"kind":"clock","uptimeMicroseconds":110,"adapterTimeMicroseconds":900}
        {"schemaVersion":1,"kind":"read-set-result","ecuFamily":"A","readSetStatus":"identified"}
        {"schemaVersion":1,"kind":"response","payload":[127,34,49]}
        {"schemaVersion":1,"kind":"read-set-result","ecuFamily":"B","readSetStatus":"skipped"}
        {"schemaVersion":1,"kind":"read-set-result","ecuFamily":"A","readSetStatus":"unsupported","diagnosticIdentifier":15,"txID":2017,"rxID":2025,"payload":[127,34,49],"text":"Rejected","uptimeMicroseconds":130}
        {"schemaVersion":1,"kind":"read-set-result","ecuFamily":"A","readSetStatus":"read","readSetTitle":"Example","adapterTimeMicroseconds":945}
        {"schemaVersion":1,"kind":"stop
        """)
        defer { try? FileManager.default.removeItem(at: folder) }
        let filter = CANSessionSummary.EventFilter.moduleResults(family: "A")
        let page = try CANSessionSummary.eventPage(from: can, offset: 1, limit: 1, filter: filter)
        #expect(page.families == ["A", "B"])
        #expect(page.readStatusCounts == ["identified": 1, "unsupported": 1, "read": 1])
        #expect(page.hasNext && page.incompleteLastEvent)
        let refusal = try #require(page.events.first)
        #expect(refusal.id == 6)
        #expect(refusal.diagnosticCode == "000F")
        #expect(refusal.readSetTitle == nil)
        #expect(refusal.text == "Rejected")
        #expect(refusal.route == "7E1 → 7E9")
        #expect(refusal.payloadHex == "7F 22 31")
        #expect(refusal.estimatedAdapterTime && refusal.adapterTimeMicroseconds == 920)
        let last = try CANSessionSummary.eventPage(from: events, offset: 2, limit: 1, filter: filter)
        #expect(!last.hasNext)
        #expect(last.events.first?.readSetTitle == "Example")
        #expect(last.events.first?.estimatedAdapterTime == false)
        let summary = try CANSessionSummary.load(from: events)
        #expect(summary.readResults == nil)
        #expect(summary.readStatusCounts["skipped"] == 1)
        let detailed = try CANSessionSummary.load(from: can, includeReadResults: true)
        let all = try CANSessionSummary.eventPage(from: events, offset: 0, filter: .moduleResults(family: nil))
        #expect(detailed.readResults == all.events)
        #expect(all.events.map(\.id) == [3, 5, 6, 7])
        #expect(detailed.state == .unterminated)
    }

    private func fixture(events text: String) throws -> (URL, URL, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let can = folder.appendingPathComponent("demo.can.log")
        let events = folder.appendingPathComponent("demo.events.jsonl")
        try Data("(0.000000) fixture 140#0102\n(0.020000) fixture 18DA10F1#0001020304050607\n".utf8).write(to: can)
        try Data(text.utf8).write(to: events)
        return (folder, can, events)
    }
}
