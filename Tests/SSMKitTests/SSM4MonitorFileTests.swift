import Foundation
import Testing
@testable import SSMKit

@Suite("Data Monitor · SSM4 recording")
struct SSM4MonitorFileTests {
    private func little<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }
    private func word(_ value: Int) -> [UInt8] { little(UInt32(value)) }
    private func header(_ tag: [UInt8]) -> [UInt8] { word(63) + tag + Array(repeating: 0, count: 60) }

    // A single synthetic signed numeric field, one seek entry and two unevenly spaced timestamps.
    private func fixture(edit: (inout [UInt8], inout [UInt8], inout [UInt8]) -> Void = { _,_,_ in }) throws -> MonitorRecording {
        var info = header([0,16,93]) + [24,1,900,1,2,555,780].flatMap(word)
        var times = header([0,16,0]) + [12,2,555,780].flatMap(word)
        let meta = [UInt8(2),0] + [1,1,0].flatMap(word) + [0,0,1,8,0] + Array(repeating: UInt8(0), count: 44)
        var field = little(UInt16(3))
        field += word(1) + word(4) + Array("Test".utf8)
        field += [0,2,1].flatMap(word) + [86] + word(0)
        field += meta
        let defs = 111, order = defs + 8 + field.count + 4, samples = order + 6, stats = samples + 28
        var file = header([14,16,85])
        file += [40,111,defs,1,order,samples,1,555,samples+4,stats,stats+24].flatMap(word)
        file += [field.count+4,1].flatMap(word) + field + word(6)
        file += word(1) + little(UInt16(3))
        file += [2,555,0,255,780,0,3].flatMap(word)
        for n in [3.0,-1.0,1.0] { file += little(n.bitPattern) }
        edit(&file,&times,&info)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (ext, bytes) in [("SSIF",file),("SDTI",times),("SDCI",info)] {
            try Data(bytes).write(to: folder.appendingPathComponent("sample." + ext))
        }
        return try MonitorRecording.load(folder.appendingPathComponent("sample.SSIF"), isCAN: false)
    }

    @Test func checksTicksScalingSummariesAndIntervals() throws {
        let result = try fixture()
        let curve = try #require(result.channels.first)
        #expect(curve.channel.unit == "V")
        #expect(curve.points.map(\.value) == [-1,3])
        #expect(curve.points.map(\.time) == [0,0.225])
        #expect(curve.interval(0...0.225)?.average == 1)
        #expect(curve.interval(0.1...0.2) == nil)
        #expect(curve.interval(0...0)?.count == 1)
        let states = MonitorSeries(channel: curve.channel, points: curve.points, labels: [3:"On"])
        #expect(states.interval(0...1) == nil)
    }

    @Test func rejectsInvalidCompanionsAndUnsupportedLayouts() {
        #expect(throws: MonitorError.self) { try fixture { _, times, _ in times[75] = 0 } }
        #expect(throws: MonitorError.self) { try fixture { file, _, _ in file[79] = 2 } }
        #expect(throws: MonitorError.self) { try fixture { file, _, _ in file[99] = 0 } }
        #expect(throws: MonitorError.self) { try fixture { file, _, _ in file[file.count-1] = 0 } }
        #expect(throws: MonitorError.self) { try fixture { _, _, info in info.removeLast() } }
        #expect(throws: MonitorError.self) { try fixture { file, _, _ in file[file.count-44] = 1 } }
    }
}
