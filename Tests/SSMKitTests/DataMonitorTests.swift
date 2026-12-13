import Foundation
import Testing
@testable import SSMKit

@Suite("Data Monitor")
struct DataMonitorTests {
    @Test func sparseTripsKeepOneOriginAndTheirRealObservationTimes() throws {
        let trip = try MonitorRecording.csv(RecordedLog.parse("""
        Observation Time (msec),CAN · Temperature (°C),ECM (V)
        500,,12.1
        100,30,
        600,32,
        300,31,
        300,31.5,
        """), name: "A")
        let temperature = try #require(trip.channels.first)
        #expect(temperature.points.map(\.value) == [30, 31, 31.5, 32])
        #expect(temperature.stats.samples == 4)
        #expect(temperature.stats.hertz == 6)
        #expect(temperature.stats.missing == 0)
        #expect(temperature.stats.maximum == 32)
        #expect(temperature.stats.gaps == 0)
        #expect(trip.channels[1].points.first?.time == 0.4)
        #expect(trip.channels[1].stats.hertz == nil)
        #expect(temperature.nearest(to: 0.23, within: 0.05)?.value == 31.5)
        #expect(temperature.nearest(to: 0.4, within: 0.03) == nil)
        #expect(temperature.nearest(to: -1, within: 0.1) == nil)
    }

    @Test func preservesMissingAndSeparatesIncompatibleOrDuplicateColumns() throws {
        let a = try MonitorRecording.csv(RecordedLog.parse("""
        Time (s),Speed (rpm),Speed (rpm),Temp (°C),Missing
        0,100,10,20,
        0.1,110,11,,
        0.2,120,12,22,
        """), name: "A")
        let b = try MonitorRecording.csv(RecordedLog.parse("Time (s),Speed (km/h),Temp (°C)\n0,60,0\n"), name: "B")
        #expect(Set(a.channels.map(\.id)).count == 4)
        #expect(a.channels[2].stats.missing == 1)
        #expect(a.channels[2].breaks == [1])
        #expect(a.channels[3].points.isEmpty)
        #expect(a.channels[3].stats.minimum == nil)
        #expect(a.sharedIDs(with: b) == [a.channels[2].id])
        #expect(b.channels[1].stats.minimum == 0)
        #expect(throws: MonitorError.self) { try MonitorRecording.csv(.parse("nothing"), name: "empty") }
    }

    @Test func gapAndSpikeSurvivePlotReductionAndInspection() throws {
        var points = (0..<1000).map { MonitorPoint(time: Double($0) / 100, value: $0 == 103 ? 99 : 2) }
        points.append(.init(time: 20, value: -2))
        let trace = MonitorSeries(channel: .init(id: "x", name: "x", unit: "", group: "Test"), points: points)
        #expect(trace.breaks == [1000])
        #expect(trace.stats.gaps == 1)
        #expect(trace.stats.maxInterval == 20 - 9.99)
        #expect(trace.nearest(to: 15, within: 0.1) == nil)
        let plot = trace.plot(in: 0...20, columns: 50)
        #expect(plot.count == 2)
        #expect(plot[0].count < 200)
        #expect(plot[0].contains { $0.value == 99 })
        #expect(plot[1].first?.value == -2)
        #expect(trace.plot(in: 13...16, columns: 50).isEmpty)
    }

    @Test func factoryIdentityIncludesFamilyNumberLabelAndUnit() {
        let key = MonitorChannel.factoryKey(family: "1", number: "2", name: "Speed", unit: "rpm")
        #expect(key != MonitorChannel.factoryKey(family: "2", number: "2", name: "Speed", unit: "rpm"))
        #expect(key != MonitorChannel.factoryKey(family: "1", number: "3", name: "Speed", unit: "rpm"))
        #expect(key != MonitorChannel.factoryKey(family: "1", number: "2", name: "Speed", unit: "mph"))
        #expect(key != MonitorChannel.factoryKey(family: "1", number: "2", name: "Speed 2", unit: "rpm"))
    }

    @Test func independentNamedSelectionsKeepUnavailableChannels() throws {
        let a = MonitorChannel(id: "A", name: "One", unit: "V", group: "ECM")
        let b = MonitorChannel(id: "B", name: "One", unit: "V", group: "TCM")
        var saved = MonitorPresets()
        try saved.save(name: "  Engine  ", channels: [a,b,a])
        try saved.save(name: "Trip", channels: [b])
        #expect(throws: MonitorError.self) { try saved.save(name: "engine", channels: [b]) }
        #expect(throws: MonitorError.self) { try saved.save(name: " ", channels: [a]) }
        #expect(throws: MonitorError.self) { try saved.save(name: "Empty", channels: []) }
        var restored = try JSONDecoder().decode(MonitorPresets.self, from: JSONEncoder().encode(saved))
        #expect(restored.items.first?.channels == [a,b])
        let id = try #require(restored.items.first?.id)
        try restored.save(name: "Revised", channels: [b,a], replacing: id)
        #expect(restored.items.first?.channels == [b,a])
        restored.remove(id: id)
        #expect(restored.items.map(\.name) == ["Trip"])
    }
}
