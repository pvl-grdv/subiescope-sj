import Foundation
import Testing
@testable import SSMKit

@Suite("Bounded streaming CAN recording import")
struct CANLogImporterTests {
    private var profile: CANProfile {
        CANDecoderTests.profile([
            .init(id: 0x100, name: "A", dlc: 1, signals: [.init(name: "a", startBit: 0, bitLength: 8)]),
            .init(id: 0x101, name: "B", dlc: 1, signals: [.init(name: "b", startBit: 0, bitLength: 8)])
        ])
    }

    private func read(_ text: String, limits: CANImportLimits = .init()) throws -> CANRecording {
        try CANLogImporter.read(data: Data(text.utf8), profile: profile, limits: limits)
    }

    @Test func sparseAlternatingFramesKeepActualTimestampAndAge() throws {
        let recording = try read("""
        (1700000000.000000001) can0 100#0A
        (1700000000.000000003) can0 101#14
        (1700000000.000000006) can0 100#1E
        """, limits: .init(chunkSize: 7))
        let a = try #require(recording.series.first { $0.signal.name == "a" })
        let b = try #require(recording.series.first { $0.signal.name == "b" })
        #expect(a.points.count == 2)
        #expect(b.points.count == 1)
        #expect(a.points[0].timestampText == "1700000000.000000001")
        #expect(a.points[1].sourceLine == 3)
        #expect(abs(a.points[1].time - 5e-9) < 1e-18)
        #expect(abs(recording.duration - 5e-9) < 1e-18)
        #expect(b.snapshot(at: 1e-9) == nil)
        #expect(a.snapshot(at: 3e-9)?.observation.value == 10)
        #expect(abs(try #require(a.snapshot(at: 3e-9)?.age) - 3e-9) < 1e-18)
        #expect(abs(try #require(b.snapshot(at: 3e-9)?.age) - 1e-9) < 1e-18)
        #expect(recording.snapshot(at: -1).isEmpty)
        #expect(recording.snapshot(at: .nan).isEmpty)
        #expect(recording.statistics.observations == 3)
        #expect(recording.statistics.plotPointsRemoved == 0)
    }

    @Test func reversedAndRepeatedTimestampsRemainDeterministic() throws {
        let recording = try read("(12.0) can0 100#01\n(11.0) can0 100#02\n(12.0) can0 100#03\n")
        #expect(recording.startTimestamp == 11)
        #expect(recording.endTimestamp == 12)
        #expect(recording.statistics.timestampReversals == 1)
        #expect(recording.series[0].points.map(\.sourceLine) == [2, 1, 3])
        #expect(recording.series[0].snapshot(at: 1)?.observation.value == 3)
        #expect(recording.series[0].snapshot(at: 1)?.observation.sourceLine == 3)
    }

    @Test func keyboardStepsBetweenDistinctRecordedTimestamps() throws {
        let series = try #require(read("""
        (1.0) can0 100#01
        (1.5) can0 100#02
        (1.5) can0 100#03
        (2.0) can0 100#04
        """).series.first)

        #expect(series.adjacentObservationTime(to: 0, forward: true) == 0.5)
        #expect(series.adjacentObservationTime(to: 0.5, forward: true) == 1)
        #expect(series.adjacentObservationTime(to: 0.5, forward: false) == 0)
        #expect(series.adjacentObservationTime(to: 0.75, forward: false) == 0.5)
        #expect(series.adjacentObservationTime(to: 1, forward: true) == nil)
        #expect(series.adjacentObservationTime(to: 0, forward: false) == nil)
        #expect(series.adjacentObservationTime(to: .nan, forward: true) == nil)
    }

    @Test func offlineGaugesExpireIndependentlyAndSeekingRestoresTheReading() throws {
        let recording = try read("(1.0) can0 100#0A\n(1.4) can0 101#14\n(2.0) can0 100#1E\n")
        let a = try #require(recording.series.first { $0.signal.name == "a" })
        let b = try #require(recording.series.first { $0.signal.name == "b" })
        let limit = ForesterCANDashboard.maximumAge
        #expect(b.snapshot(at: 0.3)?.gaugeValue(maximumAge: limit) == nil)
        #expect(a.snapshot(at: 0.5)?.gaugeValue(maximumAge: limit) == 10)
        #expect(a.snapshot(at: 0.6)?.gaugeValue(maximumAge: limit) == nil)
        #expect(b.snapshot(at: 0.6)?.gaugeValue(maximumAge: limit) == 20)
        #expect(a.snapshot(at: 1)?.gaugeValue(maximumAge: limit) == 30)
        #expect(a.snapshot(at: 0.1)?.gaugeValue(maximumAge: limit) == 10)
    }

    @Test func interfacesAndExtendedIDsAreDistinct() throws {
        let recording = try read("(1.0) can0 100#01\n(1.1) can1 100#02\n(1.2) can0 00000100#03\n")
        #expect(recording.series.count == 2)
        #expect(Set(recording.series.map(\.interface)) == ["can0", "can1"])
        #expect(recording.inventory.count == 3)
        #expect(recording.statistics.unknownIDFrames == 1)
        #expect(recording.inventory.first { $0.isExtended }?.expectedDLC == nil)
        #expect(Set(recording.series.map(\.id)).count == 2)
    }

    @Test func malformedRTRFDAndLengthMismatchAreSeparate() throws {
        let recording = try read("""
        (1.0) can0 100#01
        (2.0) can0 100#R8
        (3.0) can0 100##1AA55
        (4.0) can0 100#ABC
        (5.0) can0 100#GG
        (6.0) can0 900#01
        (7.0) can0 FFFFFFFF#01
        (8.0) can0 100#010203040506070809
        (9.0) can0 100#0102
        (10.0) can0 777#AB
        not a log record
        """)
        #expect(recording.statistics.framesRead == 3)
        #expect(recording.statistics.decodedFrames == 1)
        #expect(recording.statistics.unsupportedFrames == 2)
        #expect(recording.statistics.malformedLines == 6)
        #expect(recording.statistics.dlcMismatchFrames == 1)
        #expect(recording.statistics.unknownIDFrames == 1)
        #expect(recording.statistics.observations == 1)
    }

    @Test func exactLengthMismatchesNeverProduceMeasurements() throws {
        let text = "(1.0) can0 0D3#00000000000000\n(2.0) can0 150#0000\n(3.0) can0 0D1#00000000\n"
        let recording = try CANLogImporter.read(data: Data(text.utf8), profile: CANProfile.upstreamForesterSJ())
        #expect(recording.statistics.dlcMismatchFrames == 2)
        #expect(recording.statistics.decodedFrames == 1)
        #expect(recording.series.allSatisfy { $0.messageID == 0x0D1 })
        #expect(recording.inventory.first { $0.messageID == 0x150 }?.examplePayloads == ["0000"])
    }

    @Test func foresterBrakeFramesDecodeBothReviewedLengthsWithoutPadding() throws {
        let text = """
        (1.0) can0 0D3#00002000114407
        (1.1) can0 0D3#00000000220008FF
        (1.2) can0 0D3#000020001144
        (1.3) can0 150#117F
        (1.4) can0 150#22F0000000000000
        (1.5) can0 150#66
        (1.6) can0 150#778899
        (1.7) can0 000000D3#00002000114407
        """
        let recording = try CANLogImporter.read(data: Data(text.utf8), profile: CANProfile.foresterSJ())
        #expect(recording.statistics.framesRead == 8)
        #expect(recording.statistics.decodedFrames == 4)
        #expect(recording.statistics.dlcMismatchFrames == 3)
        #expect(recording.statistics.unknownIDFrames == 1)
        #expect(recording.statistics.observations == 14)
        let shortBrake = try #require(recording.inventory.first {
            $0.messageID == 0x0D3 && !$0.isExtended && $0.actualDLC == 7
        })
        #expect(shortBrake.expectedDLC == 8)
        #expect(shortBrake.shortDLC == 7)
        #expect(shortBrake.examplePayloads == ["00002000114407"])
        let brakeLight = try #require(recording.series.first { $0.signal.name == "Brake_Light" })
        #expect(brakeLight.points.map(\.value) == [1, 0])
        #expect(brakeLight.points.map(\.sourceLine) == [1, 2])
        let counter = try #require(recording.series.first { $0.signal.name == "COUNTER" })
        #expect(counter.points.map(\.rawBits) == [7, 8])
        let pressureFields = recording.series.filter { $0.messageID == 0x150 }
        #expect(pressureFields.count == 2)
        #expect(pressureFields.allSatisfy { $0.signal.unit == nil })
        #expect(pressureFields.first { $0.signal.name == "Brake_Pressure_Right" }?.points.map(\.value) == [17, 34])
        #expect(pressureFields.first { $0.signal.name == "Brake_Pressure_Left" }?.points.map(\.value) == [127, 240])
    }

    @Test func frameAndInputBudgetsRetainAnExactCompletePrefix() throws {
        let first = "(1.0) can0 100#01\n"
        let text = first + "(2.0) can0 100#02\n"
        let frameBound = try read(text, limits: .init(maximumFrames: 1, chunkSize: 3))
        #expect(frameBound.statistics.framesRead == 1)
        #expect(frameBound.truncationReasons == [.frameLimit])
        #expect(frameBound.series[0].points.map(\.value) == [1])
        let bytes = try read(text, limits: .init(maximumInputBytes: first.utf8.count + 5))
        #expect(bytes.truncationReasons == [.inputByteLimit])
        #expect(bytes.statistics.framesRead == 1)
        #expect(bytes.statistics.malformedLines == 0)
        #expect(bytes.statistics.bytesRead == first.utf8.count + 5)
        let exactEOF = try read(first, limits: .init(maximumFrames: 1, maximumInputBytes: first.utf8.count))
        #expect(!exactEOF.isTruncated)
    }

    @Test func successiveWindowsKeepTheRejectedFrameAndOriginalLineNumbers() throws {
        let data = Data("(1.0) can0 100#01\r\n\r\n(2.0) can0 100#02\r\n(3.0) can0 100#03".utf8)
        let limits = CANImportLimits(maximumObservations: 1, chunkSize: 40)
        var position = CANLogPosition.beginning
        for (index, sourceLine) in [1, 3, 4].enumerated() {
            let window = try CANLogImporter.read(data: data, profile: profile, startAt: position, limits: limits)
            #expect(window.series[0].points.map(\.sourceLine) == [sourceLine])
            #expect(window.series[0].points.map(\.value) == [Double(index + 1)])
            #expect(window.series[0].points.map(\.timestampText) == ["\(index + 1).0"])
            #expect(window.statistics.framesRead == 1)
            if index < 2 {
                position = try #require(window.nextPosition)
            } else {
                #expect(window.nextPosition == nil)
                #expect(!window.isTruncated)
            }
        }
    }

    @Test func aByteLimitInsideALineResumesAtTheStartOfThatLine() throws {
        let text = "(1.0) can0 100#01\n(2.0) can0 100#02\n"
        let data = Data(text.utf8)
        let limits = CANImportLimits(maximumInputBytes: 25, chunkSize: 9)
        let first = try CANLogImporter.read(data: data, profile: profile, limits: limits)
        let next = try #require(first.nextPosition)
        let second = try CANLogImporter.read(data: data, profile: profile, startAt: next, limits: limits)
        #expect(second.series[0].points.map(\.sourceLine) == [2])
        #expect(second.series[0].points.map(\.rawBits) == [2])
        #expect(second.nextPosition == nil)
    }

    @Test func rawPagesKeepUnknownFramesAndDistinguishWidthBusAndDLC() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let data = Data("""
        (1.0) can0 200#A1
        malformed
        (1.000000001) can0 00000200#B1
        (2.0) can0 200#0203
        (3.0) can1 200#C1
        (4.0) can0 200#D1
        (5.0) can0 200#E1
        """.utf8)
        try data.write(to: url)
        let window = try CANLogImporter.read(from: url, profile: profile, limits: .init(maximumFrames: 5))
        let entry = try #require(window.inventory.first { $0.interface == "can0" && !$0.isExtended && $0.actualDLC == 1 })
        let first = try CANLogImporter.readRawPage(from: url, entry: entry, through: window.endPosition, pageSize: 1)
        let second = try CANLogImporter.readRawPage(from: url, entry: entry,
            startAt: try #require(first.nextPosition), through: window.endPosition, pageSize: 1)
        #expect(first.frames.map(\.payloadHex) == ["A1"])
        #expect(second.frames.map(\.payloadHex) == ["D1"])
        #expect(second.frames.map(\.sourceLine) == [6])
        #expect(second.nextPosition == nil)

        var frames: [CANRawFrameObservation] = []
        try CANLogImporter.forEachRawFrame(from: url) { frames.append($0) }
        #expect(frames.map(\.sourceLine) == [1, 3, 4, 5, 6, 7])
        #expect(frames[1].frame.isExtended)
        #expect(frames[1].timestampText == "1.000000001")
        #expect(frames[2].payloadHex == "0203")
        #expect(frames.last?.payloadHex == "E1")
    }

    @Test func multiSignalFrameIsAtomicAtObservationBudget() throws {
        let multi = CANDecoderTests.profile([
            .init(id: 0x100, name: "A", dlc: 1, signals: [.init(name: "a", startBit: 0, bitLength: 8)]),
            .init(id: 0x101, name: "B", dlc: 1, signals: [
                .init(name: "low", startBit: 0, bitLength: 4), .init(name: "high", startBit: 4, bitLength: 4)])
        ])
        let recording = try CANLogImporter.read(data: Data("(1.0) can0 100#01\n(2.0) can0 101#32\n".utf8),
            profile: multi, limits: .init(maximumObservations: 2))
        #expect(recording.truncationReasons == [.observationLimit])
        #expect(recording.statistics.framesRead == 1)
        #expect(recording.statistics.observations == 1)
        #expect(recording.series.count == 1)
        #expect(recording.inventory.count == 1)
        #expect(recording.duration == 0)
    }

    @Test func seriesAndInventoryBudgetsIncludeInterfaces() throws {
        let buses = try read("(1.0) can0 100#01\n(2.0) can1 100#02\n", limits: .init(maximumSeries: 1))
        #expect(buses.truncationReasons == [.seriesLimit])
        #expect(buses.statistics.framesRead == 1)
        let inventory = try read("(1.0) can0 200#01\n(2.0) can0 201#02\n", limits: .init(maximumInventoryEntries: 1))
        #expect(inventory.truncationReasons == [.inventoryLimit])
        #expect(inventory.statistics.unknownIDFrames == 1)
        #expect(inventory.statistics.framesRead == 1)
    }

    @Test func inventoryExamplesAndLineBufferAreBounded() throws {
        let recording = try read("(1.0) can0 200#01\n(2.0) can0 200#02\n(3.0) can0 200#03\n" +
            String(repeating: "x", count: 10_000) + "\n(4.0) can0 100#04\n",
            limits: .init(maximumLineBytes: 32, maximumExamplesPerEntry: 2, chunkSize: 13))
        #expect(recording.statistics.malformedLines == 1)
        #expect(recording.statistics.framesRead == 4)
        #expect(recording.inventory.first { $0.messageID == 0x200 }?.examplePayloads == ["01", "02"])
        #expect(recording.inventory.first { $0.messageID == 0x200 }?.count == 3)
    }

    @Test func invalidUTF8AndSubNanosecondDataAreNotSilentlyRounded() throws {
        var data = Data([0xFF, 10])
        data.append(Data("(1.0000000001) can0 100#01\n(1.0000000010) can0 100#02".utf8))
        let recording = try CANLogImporter.read(data: data, profile: profile, limits: .init(chunkSize: 1))
        #expect(recording.statistics.malformedLines == 2)
        #expect(recording.statistics.framesRead == 1)
        #expect(recording.series[0].points[0].timestampText == "1.0000000010")
    }

    @Test func cancellationIsCheckedBeforeAndDuringReading() {
        #expect(throws: CancellationError.self) {
            try CANLogImporter.read(data: Data(), profile: profile, shouldCancel: { true })
        }
        let probe = CANCancelProbe(after: 5)
        #expect(throws: CancellationError.self) {
            try CANLogImporter.read(data: Data(String(repeating: "(1.0) can0 100#01\n", count: 100).utf8),
                profile: profile, limits: .init(chunkSize: 4), shouldCancel: { probe.check() })
        }
    }

    @Test func fileImportLeavesOriginalBytesUnchanged() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("synthetic.log")
        let data = Data("(1.0) can0 100#01\r\n(2.0) can0 101#02".utf8)
        try data.write(to: url)
        let fromFile = try CANLogImporter.read(from: url, profile: profile, limits: .init(chunkSize: 2))
        let inMemory = try CANLogImporter.read(data: data, sourceName: "synthetic.log", profile: profile, limits: .init(chunkSize: 2))
        #expect(fromFile == inMemory)
        #expect(try Data(contentsOf: url) == data)
    }

    @Test func invalidLimitsRejectBeforeReading() {
        #expect(throws: CANImportError.invalidLimits) {
            try CANLogImporter.read(data: Data(), profile: profile, limits: .init(maximumFrames: 0))
        }
    }

    @Test func directoryAndNonFileURLAreRejectedBeforeOpening() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(throws: CANImportError.unsupportedFileType) {
            try CANLogImporter.read(from: directory, profile: profile)
        }
        #expect(throws: CancellationError.self) {
            try CANLogImporter.read(from: directory, profile: profile, shouldCancel: { true })
        }
        let remote = try #require(URL(string: "https://example.invalid/recording.log"))
        #expect(throws: CANImportError.unsupportedFileType) {
            try CANLogImporter.read(from: remote, profile: profile)
        }
    }

    #if !os(Windows)
    @Test func symlinkTargetMustBeRegularAndSourceNameIsPreserved() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("actual.log")
        try Data("(1.0) can0 100#01\n".utf8).write(to: target)
        let fileLink = directory.appendingPathComponent("selected.log")
        try FileManager.default.createSymbolicLink(at: fileLink, withDestinationURL: target)
        let recording = try CANLogImporter.read(from: fileLink, profile: profile)
        #expect(recording.sourceName == "selected.log")
        #expect(recording.statistics.framesRead == 1)
        let directoryLink = directory.appendingPathComponent("directory.log")
        try FileManager.default.createSymbolicLink(at: directoryLink, withDestinationURL: directory)
        #expect(throws: CANImportError.unsupportedFileType) {
            try CANLogImporter.read(from: directoryLink, profile: profile)
        }
    }
    #endif
}

private final class CANCancelProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var checks = 0
    private let threshold: Int
    init(after threshold: Int) { self.threshold = threshold }
    func check() -> Bool {
        lock.lock(); defer { lock.unlock() }
        checks += 1
        return checks >= threshold
    }
}
