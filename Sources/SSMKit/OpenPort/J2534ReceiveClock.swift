import Foundation

/// Maps ordered J2534 broadcast timestamps to host uptime. Reading the queue gives
/// an upper bound on acquisition time, while the 32-bit adapter clock supplies intervals.
package struct J2534ReceiveClock {
    private var previous: (tick: UInt32, time: TimeInterval, readAt: TimeInterval)?
    private static let wrapInterval = (Double(UInt32.max) + 1) / 1_000_000

    package init() {}

    package mutating func times(for ticks: [UInt32], readAt now: TimeInterval) -> [TimeInterval] {
        guard let first = ticks.first, let last = ticks.last else { return [] }
        var elapsed: UInt64 = 0
        var preceding = first
        let offsets = ticks.map { tick in
            elapsed += UInt64(tick &- preceding)
            preceding = tick
            return Double(elapsed) / 1_000_000
        }
        let span = Double(elapsed) / 1_000_000
        let floor = previous?.time ?? 0
        let room = max(0, now - floor)
        // After a sufficiently long silence, the number of intervening wraps is unknown.
        let gap: TimeInterval
        if let previous, now - previous.readAt < Self.wrapInterval {
            gap = Double(first &- previous.tick) / 1_000_000
        } else {
            gap = max(0, room - span)
        }
        let times: [TimeInterval]
        if span <= room {
            // Move this batch earlier if needed, retaining all its measured intervals.
            let start = floor + min(gap, room - span)
            times = offsets.map { min(now, start + $0) }
        } else {
            // Consecutive reads of a backlog can arrive closer together than one batch's
            // adapter span. Published times cannot move; fit these frames in the remaining
            // host interval, proportionally, including the gap from the preceding frame.
            let scale = room / (gap + span)
            times = offsets.map { min(now, floor + (gap + $0) * scale) }
        }
        previous = (last, times[times.count - 1], now)
        return times
    }
}
