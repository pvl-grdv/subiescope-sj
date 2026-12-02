import Foundation
import SSMKit
import Testing

@Suite("Offline diagnostic snapshot block results")
struct DiagnosticSnapshotBlockTests {
    private typealias Snapshot = DiagnosticSnapshot
    private let date = Date(timeIntervalSinceReferenceDate: 810)
    private let engine = Snapshot.Block(id: "engine", name: "Engine")
    private let camera = Snapshot.Block(id: "camera", name: "Camera")

    @Test func partitionsMixedReportsAndLeavesOriginalRowsAndTimestampsIntact() throws {
        let explicit = Snapshot.Row(label: "Condition", value: "Failed", block: camera)
        let engineRow = Snapshot.Row(label: "Engine speed", value: "1200")
        let mixed = Snapshot.Report(id: "scan", section: .modules, title: "Overview", capturedAt: date,
                                    rows: [engineRow, explicit, explicit], note: "Partial scan", block: engine)
        let generic = Snapshot.Report(id: "other", section: .checks, title: "Unscoped", capturedAt: date,
                                      rows: [.init(label: "Camera", value: "unknown")])
        let snapshot = Snapshot(id: UUID(), vehicle: .init(name: "Example"), reports: [mixed, generic])
        let original = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(Snapshot.self, from: original)

        #expect(decoded.blockResults.map(\.id) == ["camera", "engine", "unassigned"])
        let partial = try #require(decoded.blockResults.first?.reports.first)
        #expect(partial.rows == [explicit, explicit])
        #expect(partial.block == camera && partial.note == mixed.note && partial.capturedAt == date)
        #expect(decoded.blockResults[1].reports[0].rows == [engineRow])
        #expect(decoded.reports == [mixed, generic])
    }

    @Test func olderWriterRoutesAndUnambiguousECUsResolveWithoutCatalog() throws {
        let bytes = Data("""
        {"id":"06111111-1111-4111-8111-111111111111","vehicle":{"name":"Bench"},
         "reports":[
           {"id":"software-99","section":"modules","title":"Software","capturedAt":9,"rows":[]},
           {"id":"ecu-identification","section":"modules","title":"Scan","capturedAt":10,"rows":[
             {"label":"Recorded name","value":"Matched","detail":"771 → 779 · ECU 99"},
             {"label":"Offline route","value":"No reply","detail":"772 → 77A"},
             {"label":"Unresolved","value":"Rejected","detail":"unknown"}]},
           {"id":"module-771 → 779","section":"codes","title":"Codes","capturedAt":11,"rows":[],"note":"Empty response"},
           {"id":"ssm4.na.forester17my.99.12","section":"modules","title":"Reading","capturedAt":12,"rows":[]},
           {"id":"ssm4.na.forester17my.42.13","section":"modules","title":"Reading","capturedAt":13,"rows":[]},
           {"id":"engine-ssm","section":"codes","title":"Original SSM","capturedAt":14,"rows":[]},
           {"id":"anything","section":"codes","title":"Recorded name • 771 → 779","capturedAt":15,"rows":[]},
           {"id":"module-771 → IS NOT AN ID","section":"codes","title":"Codes","capturedAt":16,"rows":[]}]}
        """.utf8)
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: bytes)
        let groups = Dictionary(uniqueKeysWithValues: snapshot.blockResults.map { ($0.id, $0) })
        let matched = try #require(groups["can-771-779"])
        #expect(matched.name == "Recorded name")
        #expect(matched.reports.map(\.id) == ["software-99", "ecu-identification", "module-771 → 779", "ssm4.na.forester17my.99.12"])
        #expect(matched.reports[1].rows.map(\.label) == ["Recorded name"])
        #expect(matched.reports[2].rows.isEmpty && matched.reports[2].note == "Empty response")
        #expect(groups["can-772-77A"]?.reports.first?.rows.first?.value == "No reply")
        #expect(groups["ecu-42"]?.reports.count == 1)
        #expect(groups["engine"]?.reports.map(\.id) == ["engine-ssm"])
        #expect(groups["unassigned"]?.reports.map(\.id) == ["ecu-identification", "anything", "module-771 → IS NOT AN ID"])
    }

    @Test func multipleRecordedRoutesDoNotResolveAnECUToTheFirstMatch() throws {
        let identification = Snapshot.Report(id: "ecu-identification", section: .modules, title: "Identification", rows: [
            .init(label: "One", value: "Matched", detail: "700 → 708 · ECU 9"),
            .init(label: "Two", value: "Matched", detail: "701 → 709 · ECU 9"),
            .init(label: "Shared tables", value: "Ambiguous", detail: "702 → 70A · ECU 12, 13")])
        let software = ["9", "12"].map {
            Snapshot.Report(id: "software-\($0)", section: .modules, title: "Software", rows: [])
        }
        let snapshot = Snapshot(id: UUID(), vehicle: .init(name: "Example"), reports: [identification] + software)
        #expect(snapshot.blockResults.map(\.id) == ["can-700-708", "can-701-709", "can-702-70A", "ecu-12", "ecu-9"])
    }

    @Test func distinguishesEmptyCodeReportFromUnsupportedRejectedAndTimedOutRequests() throws {
        let endpoint = DiagnosticEndpoint(requestID: 0x700, responseID: 0x708)
        let reply = DiagnosticReply(responseID: endpoint.responseID, payload: [], receivedAt: date)
        let empty = Snapshot.Report.moduleCodes(.init(reply: reply, statusAvailabilityMask: 0xFF, records: []), endpoint: endpoint)
        let codes = Snapshot.Report.moduleCodes(.init(reply: reply, statusAvailabilityMask: 0xFF,
            records: [.init(code: 0xD00123, status: 8)]), endpoint: endpoint)
        let timeout = Snapshot.Report.moduleCodeFailure(.timeout("status"), endpoint: endpoint, capturedAt: date)
        let unsupported = Snapshot.Report.moduleCodeFailure(.negativeResponse(service: 0x19, code: 0x12), endpoint: endpoint)
        let rejected = Snapshot.Report.moduleCodeFailure(.negativeResponse(service: 0x19, code: 0x22), endpoint: endpoint)
        #expect(empty.block == .init(endpoint: endpoint) && empty.rows.isEmpty)
        #expect(empty.capturedAt == date && empty.note == "No records for the requested status mask.")
        #expect(codes.rows == [.init(label: "D00123", value: "Status 0x08")])
        #expect(timeout.rows.first?.value == "Read timed out" && timeout.capturedAt == date)
        #expect(unsupported.rows.first?.value == "Function not supported")
        #expect(rejected.rows.first?.value == "Request rejected")
    }

    @Test func sameReportIDFromDifferentBlocksSurvivesSavingAndUpdating() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = DiagnosticSnapshotStore(directory: url)
        let session = UUID()
        let vehicle = Snapshot.Vehicle(name: "Example")
        func report(_ block: Snapshot.Block, _ time: Double) -> Snapshot.Report {
            .init(id: "status", section: .codes, title: "Status", capturedAt: Date(timeIntervalSinceReferenceDate: time),
                  rows: [], block: block)
        }
        _ = try store.record(sessionID: session, vehicle: vehicle, report: report(engine, 5))
        _ = try store.record(sessionID: session, vehicle: vehicle, report: report(camera, 7))
        _ = try store.record(sessionID: session, vehicle: vehicle, report: report(engine, 9))
        let current = try store.record(sessionID: session, vehicle: vehicle, report: report(engine, 8))
        #expect(current.reports == [report(engine, 9), report(camera, 7)])
        let saved = try store.save(current)
        #expect(try store.loadSaved(id: saved.id)?.blockResults == current.blockResults)
        let extended = DiagnosticEndpoint(requestID: 0x700, responseID: 0x708, baudRate: 250_000, extendedID: true)
        #expect(Snapshot.Block(endpoint: extended).id == "can-700-708-extended-250000")
    }
}
