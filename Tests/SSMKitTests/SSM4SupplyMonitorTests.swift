import Foundation
import Testing
@testable import SSMKit

@Suite struct SSM4SupplyMonitorTests {
    @Test func descendingReadingsInsideChargingRangeAllowReadOnlyWork() throws {
        for samples in [[14.5, 14.4, 14.2], [14.9, 14.2, 13.4]] {
            var monitor = SSM4SupplyMonitor()
            for volts in samples { try monitor.check(volts) }
        }
    }

    @Test func fallingAcrossOrOutsideEitherBoundaryReportsTheThreeObservations() throws {
        for samples in [[13.600, 13.520, 13.399], [14.901, 14.870, 14.700], [12.800, 12.750, 12.600]] {
            var monitor = SSM4SupplyMonitor(activity: "OpenPort")
            try monitor.check(samples[0])
            try monitor.check(samples[1])
            do {
                try monitor.check(samples[2])
                Issue.record("A sustained drop outside the charging range should stop the read")
            } catch {
                let detail = error.localizedDescription
                #expect(detail.contains("OpenPort") && detail.contains("falling"))
                for value in samples {
                    #expect(detail.contains(String(format: "%.3f V", locale: Locale(identifier: "en_US_POSIX"), value)))
                }
            }
        }
    }

    @Test func absoluteLimitsAreInclusiveAndInvalidValuesStopImmediately() throws {
        for volts in [10.5, 16.0] {
            var monitor = SSM4SupplyMonitor()
            try monitor.check(volts)
        }
        for volts in [10.499, 16.001, .nan, .infinity, -.infinity] {
            var monitor = SSM4SupplyMonitor()
            #expect(throws: DiagnosticTransportError.self) { try monitor.check(volts) }
        }
    }

    @Test func smallAndInterruptedDropsOutsideChargingRangeStillPass() throws {
        var monitor = SSM4SupplyMonitor()
        for volts in [12.8, 12.76, 12.7, 12.7, 12.51, 12.6] { try monitor.check(volts) }
    }
}
