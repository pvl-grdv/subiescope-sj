import Foundation
import Testing
@testable import SSMKit

@Suite struct DiagnosticSnapshotTests {
    private let vehicle = DiagnosticSnapshot.Vehicle(name: "Forester SJ NA MY2017",
                                                      profileID: "NA-17MY", vin: "JF2SJ0000H0000000")

    @Test func latestRestoresCompletedReportsFromOneSession() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DiagnosticSnapshotStore(directory: directory)
        let session = UUID()
        let codes = report("engine", section: .codes, seconds: 100, value: "No trouble codes")
        let modules = report("engine", section: .modules, seconds: 200, value: "Matched SSMID")

        #expect(try store.loadLatest() == nil)
        _ = try store.record(sessionID: session, vehicle: vehicle, report: codes)
        let snapshot = try store.record(sessionID: session, vehicle: vehicle, report: modules)

        #expect(snapshot.id == session)
        #expect(snapshot.reports == [codes, modules])
        #expect(snapshot.date == modules.capturedAt)
        let reopenedStore = DiagnosticSnapshotStore(directory: directory)
        #expect(try reopenedStore.loadLatest() == snapshot)
    }

    @Test func laterReportReplacesOnlyTheMatchingSectionAndID() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DiagnosticSnapshotStore(directory: directory)
        let session = UUID()
        let initial = report("engine", section: .codes, seconds: 100, value: "No trouble codes")
        let modules = report("engine", section: .modules, seconds: 200, value: "Matched SSMID")
        let updated = report("engine", section: .codes, seconds: 300, value: "P0420")

        _ = try store.record(sessionID: session, vehicle: vehicle, report: initial)
        _ = try store.record(sessionID: session, vehicle: vehicle, report: modules)
        let latest = try store.record(sessionID: session, vehicle: vehicle, report: updated)
        let afterLateOldReport = try store.record(sessionID: session, vehicle: vehicle, report: initial)

        #expect(latest.reports == [updated, modules])
        #expect(afterLateOldReport == latest)
        #expect(try store.loadLatest() == latest)
    }

    @Test func newSessionStartsFreshAndManualSnapshotsKeepTheirOwnCopies() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DiagnosticSnapshotStore(directory: directory)
        let firstSession = UUID()
        let codes = report("engine", section: .codes, seconds: 100, value: "P0420")
        let charging = report("charging", section: .checks, seconds: 200, value: "12.7 V")
        let anotherVehicle = DiagnosticSnapshot.Vehicle(name: "Outback", profileID: "NA-19MY")

        let first = try store.record(sessionID: firstSession, vehicle: vehicle, report: codes)
        let firstSaved = try store.save(first)
        let secondSaved = try store.save(first)
        let latest = try store.record(sessionID: UUID(), vehicle: anotherVehicle, report: charging)

        #expect(firstSaved.id != first.id)
        #expect(secondSaved.id != firstSaved.id)
        #expect(firstSaved.date == first.date)
        #expect(firstSaved.vehicle == first.vehicle)
        #expect(latest.vehicle == anotherVehicle)
        #expect(latest.reports == [charging])

        let reopenedStore = DiagnosticSnapshotStore(directory: directory)
        #expect(try reopenedStore.loadLatest() == latest)
        let saved = try reopenedStore.loadSaved()
        #expect(Set(saved.map(\.id)) == [firstSaved.id, secondSaved.id])
        #expect(saved.allSatisfy { $0.reports == [codes] })
    }

    @Test func newReadRecoversFromMalformedLatestWithoutDiscardingOriginalBytes() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let latestFile = directory.appendingPathComponent("latest.json")
        let malformed = Data("{ broken snapshot".utf8)
        try malformed.write(to: latestFile)
        let store = DiagnosticSnapshotStore(directory: directory)

        #expect(throws: DecodingError.self) { try store.loadLatest() }
        let captured = try store.record(sessionID: UUID(), vehicle: vehicle,
                                        report: report("engine", section: .codes, seconds: 100, value: "P0420"))

        #expect(try store.loadLatest() == captured)
        let copies = try FileManager.default.contentsOfDirectory(
            at: directory.appendingPathComponent("Corrupt"), includingPropertiesForKeys: nil)
        #expect(copies.count == 1)
        let copy = try #require(copies.first)
        #expect(try Data(contentsOf: copy) == malformed)
    }

    @Test func unreadableArchiveEntryDoesNotHideOtherSnapshots() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DiagnosticSnapshotStore(directory: directory)
        let latest = try store.record(sessionID: UUID(), vehicle: vehicle,
                                      report: report("charging", section: .checks, seconds: 100, value: "12.7 V"))
        let saved = try store.save(latest)
        let damagedFile = directory.appendingPathComponent("Saved/\(UUID().uuidString).json")
        let malformed = Data("not a snapshot".utf8)
        try malformed.write(to: damagedFile)
        var unreadable: [URL] = []

        let recovered = try store.loadSaved { url, _ in unreadable.append(url) }

        #expect(recovered == [saved])
        #expect(unreadable.map { $0.resolvingSymlinksInPath() } == [damagedFile.resolvingSymlinksInPath()])
        #expect(try Data(contentsOf: damagedFile) == malformed)
    }

    #if !os(Windows)
    @Test func snapshotsKeepVINAndRepliesInPrivateFiles() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DiagnosticSnapshotStore(directory: directory)
        let snapshot = try store.record(sessionID: UUID(), vehicle: vehicle,
                                        report: report("charging", section: .checks, seconds: 100, value: "12.7 V"))
        _ = try store.save(snapshot)

        let manager = FileManager.default
        let enumerator = try #require(manager.enumerator(at: directory, includingPropertiesForKeys: nil))
        let descendants = enumerator.compactMap { $0 as? URL }
        #expect(descendants.filter { $0.pathExtension == "json" }.count == 2)
        for url in [directory] + descendants {
            let attributes = try manager.attributesOfItem(atPath: url.path)
            let permissions = try #require(attributes[.posixPermissions] as? Int)
            #expect(permissions == (attributes[.type] as? FileAttributeType == .typeDirectory ? 0o700 : 0o600))
        }
    }
    #endif

    private func report(_ id: String, section: DiagnosticSnapshot.Section, seconds: Double,
                        value: String) -> DiagnosticSnapshot.Report {
        .init(id: id, section: section, title: id, capturedAt: Date(timeIntervalSince1970: seconds),
              rows: [.init(label: "Reported value", value: value, detail: "Raw reply")], note: "Complete")
    }

    private func makeDirectory() throws -> URL {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return parent
    }
}
