import Foundation
import Testing
@testable import SSMKit

@Suite struct OpenPortStandaloneTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    @Test func preparesOnlyTheReviewedADCProfile() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let original = sourceRoot.appendingPathComponent("configs/adc-only/logcfg.txt")
        let file = try OpenPortStandalone.prepareADC(in: directory)
        #expect(file.lastPathComponent == "logcfg.txt")
        #expect(try Data(contentsOf: file) == Data(contentsOf: original))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["logcfg.txt"])
    }

    @Test func concurrentPreparationKeepsOneCompleteFile() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let successes = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 {
                group.addTask { (try? OpenPortStandalone.prepareADC(in: directory)) != nil }
            }
            var count = 0
            for await success in group where success { count += 1 }
            return count
        }
        #expect(successes == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["logcfg.txt"])
    }

    @Test func preservesAnExistingConfigurationAndTrip() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("logcfg.txt")
        let trip = directory.appendingPathComponent("log1.csv")
        let content = Data("Original file".utf8)
        try content.write(to: file)
        try content.write(to: trip)
        #expect(throws: (any Error).self) { try OpenPortStandalone.prepareADC(in: directory) }
        #expect(try Data(contentsOf: file) == content)
        #expect(try Data(contentsOf: trip) == content)
    }

    #if canImport(Darwin)
    @Test func preservesADanglingConfigurationSymlink() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("logcfg.txt")
        let missing = directory.appendingPathComponent("missing")
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: missing)
        #expect(throws: (any Error).self) { try OpenPortStandalone.prepareADC(in: directory) }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path) == missing.path)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }
    #endif

    @Test func exclusiveCreateFallbackPublishesOnceAndPreservesTheWinner() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("logcfg.txt")
        let first = Data("ADC".utf8)
        try OpenPortStandalone.createConfiguration(first, at: url)
        #expect(throws: (any Error).self) {
            try OpenPortStandalone.createConfiguration(Data("replacement".utf8), at: url)
        }
        #expect(try Data(contentsOf: url) == first)
    }

    @Test func requiresAnExistingDirectory() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let missing = directory.appendingPathComponent("missing")
        #expect(throws: (any Error).self) { try OpenPortStandalone.prepareADC(in: missing) }
        #expect(!FileManager.default.fileExists(atPath: missing.path))
        let file = directory.appendingPathComponent("ordinary-file")
        try Data().write(to: file)
        #expect(throws: (any Error).self) { try OpenPortStandalone.prepareADC(in: file) }
    }
}
