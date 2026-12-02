import Testing
@testable import SSMKit

struct J2534ReceiveClockTests {
    @Test func queuedBatchesStayInOrderAndInsideTheirHostReadTimes() {
        var clock = J2534ReceiveClock()
        let first = clock.times(for: (0..<64).map { UInt32($0 * 1000) }, readAt: 10)
        let second = clock.times(for: (64..<128).map { UInt32($0 * 1000) }, readAt: 10.001)
        #expect(abs(first[0] - 9.937) < 0.000001)
        #expect(abs(first[63] - 10) < 0.000001)
        #expect(second.count == 64)
        #expect(zip(first + second, (first + second).dropFirst()).allSatisfy { $0 < $1 })
        #expect(second[63] <= 10.001)
        #expect(abs(second[63] - 10.001) < 0.000001)
    }

    @Test func preservesIntervalsAcrossWrapAndWhileCatchingUp() {
        var clock = J2534ReceiveClock()
        let wrapped = clock.times(for: [UInt32.max - 1499, UInt32.max - 499], readAt: 99.999)
        let next = clock.times(for: [500, 1500, 2500], readAt: 100.003)
        let times = wrapped + next
        #expect(zip(times, times.dropFirst()).allSatisfy { abs(($1 - $0) - 0.001) < 0.000001 })

        // A long gap alone can absorb the timing discrepancy; keep the 3 ms within this batch.
        let burst = clock.times(for: [12_500, 15_500], readAt: 100.006)
        #expect(burst[0] >= next[2])
        #expect(abs((burst[1] - burst[0]) - 0.003) < 0.000001)
    }

    @Test func equalTicksOrHostTimesKeepEveryFrameAndLongIdleReanchors() {
        var clock = J2534ReceiveClock()
        #expect(clock.times(for: [1000, 1000], readAt: 1) == [1, 1])
        #expect(clock.times(for: [], readAt: 1).isEmpty)
        #expect(clock.times(for: [2000, 3000], readAt: 1) == [1, 1])
        let later = clock.times(for: [3000, 4000], readAt: 5000)
        #expect(abs(later[0] - 4999.999) < 0.000001)
        #expect(abs(later[1] - 5000) < 0.000001)
    }
}
