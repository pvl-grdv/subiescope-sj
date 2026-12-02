import Foundation
import Testing
@testable import SSMKit

@Suite struct DiagnosticSnapshotImportTests {
    @Test func repeatedAndConcurrentImportsKeepOneArchiveEntryAndTheLatestSession() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("external.json")
        let store = DiagnosticSnapshotStore(directory: dir.appendingPathComponent("archive"))
        let report = DiagnosticSnapshot.Report(id: "inspection", section: .checks, title: "Inspection",
                                              capturedAt: Date(timeIntervalSince1970: 100), rows: [])
        let latest = try store.record(sessionID: UUID(), vehicle: .init(name: "Last vehicle"), report: report)
        let file = DiagnosticSnapshot(id: UUID(), vehicle: .init(name: "Archived vehicle"), reports: [report])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let original = try encoder.encode(file)
        try original.write(to: url)

        try await withThrowingTaskGroup(of: DiagnosticSnapshot.self) { group in
            for _ in 0..<6 { group.addTask { try store.importSaved(from: url) } }
            for try await snapshot in group { #expect(snapshot == file) }
        }
        #expect(try store.loadSaved() == [file])
        #expect(try store.loadLatest() == latest)
        #expect(try Data(contentsOf: url) == original)

        let conflict = DiagnosticSnapshot(id: file.id, vehicle: .init(name: "Other"), reports: [])
        try JSONEncoder().encode(conflict).write(to: url)
        #expect(throws: DiagnosticSnapshotFileError.self) { try store.importSaved(from: url) }
        #expect(try store.loadSaved() == [file])
        #expect(try store.loadLatest() == latest)
    }

    @Test func invalidFileCannotCreateArchiveDirectories() throws {
        let manager = FileManager.default
        let dir = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: dir) }
        let url = dir.appendingPathComponent("unrelated.json")
        try Data(#"{"reports":[]}"#.utf8).write(to: url)
        let archive = dir.appendingPathComponent("archive")
        #expect(throws: DecodingError.self) { try DiagnosticSnapshotStore(directory: archive).importSaved(from: url) }
        #expect(!manager.fileExists(atPath: archive.path))
    }
}
