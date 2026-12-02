import Foundation
import Testing
@testable import SSMKit

@Suite("Virtual dyno from sparse acquisitions")
struct SparseDynoTests {
    /// RPM at 2.5 Hz and throttle/speed between RPM observations. Extra battery
    /// events increase CSV row rate without changing any RPM measurement.
    private func pullLog(extraEvents: Bool, refreshThrottle: Bool = true) -> RecordedLog {
        let settings = DynoSettings()
        var csv = "Time (msec),Engine Speed (rpm),Throttle Opening Angle (%),Vehicle Speed (km/h),Battery Voltage (V)\n"
        for i in 0...160 {
            let t = Double(i) / 20
            let rpm = 2_500 + 500 * (t - 0.2)
            if i % 8 == 4 {
                csv += "\(i * 50),\(rpm),,,\n"
            } else if i % 8 == 0 && (refreshThrottle || i == 0) {
                csv += "\(i * 50),,100,\(settings.speed(rpm: rpm, gear: 3) * 3.6),\n"
            } else if extraEvents {
                csv += "\(i * 50),,,,14\n"
            }
        }
        return RecordedLog.parse(csv)
    }

    @Test func interleavedThrottleStillFindsAPullAndFinitePower() throws {
        let log = pullLog(extraEvents: false)
        let pull = try #require(VirtualDyno.findPulls(in: log).first)
        #expect(VirtualDyno.findPulls(in: log).count == 1)
        #expect(log.values[0][pull.lowerBound].isFinite)
        #expect(log.values[0][pull.upperBound].isFinite)
        var settings = DynoSettings()
        settings.gear = nil
        #expect(VirtualDyno.detectGear(log: log, rows: pull, settings: settings) == 3)
        let run = try #require(VirtualDyno.run(log: log, rows: pull, settings: settings))
        #expect(run.points.count >= 10)
        #expect(run.points.allSatisfy { $0.wheelPower.isFinite && $0.torque.isFinite })
        #expect(run.quality.verdict == .retry)
        #expect(run.quality.issues.contains { $0.contains("2.5 RPM samples per second") })
    }

    @Test func unrelatedEventsDoNotInflateSamplingRateOrChangeThePowerCurve() throws {
        let sparse = pullLog(extraEvents: false)
        let busy = pullLog(extraEvents: true)
        #expect(busy.rowCount > sparse.rowCount * 3)
        let settings = DynoSettings()
        let a = try #require(VirtualDyno.runs(log: sparse, settings: settings).first)
        let b = try #require(VirtualDyno.runs(log: busy, settings: settings).first)
        #expect(a.points.count == b.points.count)
        for (lhs, rhs) in zip(a.points, b.points) {
            #expect(lhs.rpm == rhs.rpm)
            #expect(abs(lhs.wheelPower - rhs.wheelPower) < 0.000_001)
        }
        #expect(a.duration == b.duration)
        #expect(a.quality.verdict == b.quality.verdict)
        #expect(a.quality.issues == b.quality.issues)
    }

    @Test func staleThrottleEndsThePullInsteadOfRemainingFullThrottleForever() throws {
        let log = pullLog(extraEvents: true, refreshThrottle: false)
        let pull = try #require(VirtualDyno.findPulls(in: log).first)
        #expect(log.time[pull.upperBound] <= 5)
        #expect(log.time[pull.upperBound] >= 4)
    }

    @Test func longGapsBetweenRealRPMObservationsSplitPulls() {
        let log = RecordedLog.parse("""
        Time (msec),Engine Speed (rpm),Throttle Opening Angle (%)
        0,,100
        200,2500,
        1200,3100,
        2200,3700,
        3200,4300,
        6200,,100
        7200,,100
        8600,4500,
        9600,5100,
        10600,5700,
        11600,6300,
        """)
        let pulls = VirtualDyno.findPulls(in: log)
        #expect(pulls.count == 2)
        #expect(pulls.first == 1...4)
        #expect(pulls.last == 7...10)
    }

    @Test func aThrottleLiftBetweenRPMEventsInterruptsThePull() {
        let log = RecordedLog.parse("""
        Time (msec),Engine Speed (rpm),Throttle Opening Angle (%)
        0,,100
        200,2500,
        1200,3100,
        2200,3700,
        3200,4300,
        3300,,0
        3400,,100
        4200,4400,
        5200,5000,
        6200,5600,
        7200,6200,
        """)
        let pulls = VirtualDyno.findPulls(in: log)
        #expect(pulls == [1...4, 7...10])
    }
}
