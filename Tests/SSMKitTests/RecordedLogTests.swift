import Foundation
import Testing
@testable import SSMKit

@Suite("Recorded CSV playback")
struct RecordedLogTests {
    @Test func mixedOpenPortObservationsSurviveFileRenamingAndOutOfOrderArrival() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        defer { try? FileManager.default.removeItem(at: url) }
        let columns: [CSVLogWriter.Column] = [
            .init(id: "rpm", title: "CAN · Measured Engine RPM", conversion: .init(units: "rpm", expression: "x", format: "0")),
            .init(id: "v", title: "Control Module Voltage", conversion: .init(units: "V", expression: "x", format: "0.0")),
        ]
        let start = Date(timeIntervalSince1970: 1000)
        let writer = try CSVLogWriter(url: url, columns: columns, startTime: start, observationRows: true)
        writer.append(time: start.addingTimeInterval(0.250), values: ["v": 14.3])
        writer.append(time: start.addingTimeInterval(0.125), values: ["rpm": 810])
        writer.close()

        let log = try RecordedLog.load(url)
        #expect(log.observationRows)
        #expect(VirtualDyno.columns(log)?.rpm == 0)
        #expect(VirtualDyno.columns(RecordedLog.parse("Observation Time (msec),CAN · TCM Requested Engine RPM (rpm)\n0,810")) == nil)
        #expect(log.time == [0, 0.125])
        #expect(log.values[0][0] == 810 && log.values[0][1].isNaN)
        #expect(log.values[1][0].isNaN && log.values[1][1] == 14.3)
    }

    @Test func secondsAndMillisecondsUseTheirOwnClockScale() {
        let seconds = RecordedLog.parse("""
        Time (s),Engine Speed (rpm),CVT Temperature [°C]
        9.50,500,
        9.75,,50
        10.00,600,inf
        """)
        let milliseconds = RecordedLog.parse("""
        elapsed_ms,Engine Speed (rpm),CVT Temperature [°C]
        9500,500,
        9750,,50
        10000,600,inf
        """)
        #expect(seconds.time == [0, 0.25, 0.5])
        #expect(milliseconds.time == seconds.time)
        #expect(!seconds.observationRows && !milliseconds.observationRows)
        #expect(seconds.columns.map(\.name) == ["Engine Speed", "CVT Temperature"])
        #expect(seconds.columns.map(\.units) == ["rpm", "°C"])
        #expect(seconds.values[0][1].isNaN && seconds.values[1][0].isNaN && seconds.values[1][2].isNaN)
        #expect(seconds.values[1][1] == 50 && milliseconds.values[0][2] == 600)
    }

    @Test func preservesIndividualBaselineResponseTimesAndMissingChannels() {
        let log = RecordedLog.parse("""
        utc,elapsed_s,pid,name,value,unit,latency_ms
        2026-01-01T12:00:00Z,0.375,0C,rpm,800,rpm,50
        2026-01-01T12:00:00Z,0.5,05,coolant,58,degC,60
        2026-01-01T12:00:00Z,0.5,0C,rpm,805,rpm,40
        2026-01-01T12:00:01Z,0.75,05,coolant,NaN,degC,50
        2026-01-01T12:00:01Z,0.875,05,coolant,141,degF,50
        """)
        #expect(log.time == [0, 0.125, 0.125, 0.375])
        #expect(log.row(at: 0.125) == 2)
        #expect(log.columns.map(\.name) == ["rpm [PID 0C]", "coolant [PID 05]"])
        #expect(log.columns.map(\.units) == ["rpm", "degC"])
        #expect(log.values[0].filter(\.isFinite) == [800, 805])
        #expect(log.values[1].filter(\.isFinite) == [58])
    }

    @Test func handlesLegacyLocaleQuotesMidnightAndRepeatedHeaders() {
        let log = RecordedLog.parse("""
        Time;"Probe, ""A"" (V)";Engine Speed (rpm)
        23:59:59.75;12,1;1000
        Time;"Probe, ""A"" (V)";Engine Speed (rpm)
        00:00:00.25;12,2;1010
        00:00:00.50;12,5;1015
        """)
        #expect(log.columns.map(\.name) == ["Probe, \"A\"", "Engine Speed"])
        #expect(log.values == [[12.1, 12.2, 12.5], [1000, 1010, 1015]])
        #expect(log.time == [0, 0.5, 0.75])
    }

    @Test func chronologicalOrderKeepsEqualTimeRecordsAndTheirValues() {
        let log = RecordedLog.parse("""
        Time (s),Channel (V)
        6,100
        4,90
        NaN,85
        4,95
        5,97
        1e200,1
        """)
        #expect(log.time == [0, 0, 1, 2])
        #expect(log.values == [[90, 95, 97, 100]])
        #expect(log.row(at: 0) == 1)
    }
}
