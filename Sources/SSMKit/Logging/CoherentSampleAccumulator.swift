import Foundation

/// A derived view of recently observed values, not a new acquisition. Values carried
/// from earlier events retain their original measurement times and are identified
/// separately from observations accepted during this event.
public struct CoherentSampleSnapshot: Sendable {
    public let time: Date
    public let values: [String: Double]
    public let measurementTimes: [String: Date]
    public let updatedIDs: Set<String>
    public let maximumAge: TimeInterval

    public var carriedIDs: Set<String> { Set(values.keys).subtracting(updatedIDs) }
}

/// Supplies bounded context for conditions involving independently polled signals.
/// Never use its output as fresh acquisition data or write it as a raw log sample.
/// No interpolation is performed. A value is usable through `maximumAge` seconds
/// after its source measurement, even when other signals continue to arrive.
public struct CoherentSampleAccumulator: Sendable {
    public let maximumAge: TimeInterval

    private struct Observation: Sendable {
        var value: Double
        var time: Date
    }
    private var observations: [String: Observation] = [:]
    private var lastEventTime: Date?

    public init(maximumAge: TimeInterval = 5) {
        precondition(maximumAge.isFinite && maximumAge >= 0, "Measurement age must be finite and nonnegative")
        self.maximumAge = maximumAge
    }

    public mutating func reset() {
        observations.removeAll(keepingCapacity: true)
        lastEventTime = nil
    }

    /// Accepts only finite, nonfuture observations within the age bound. Older or
    /// repeated per-signal timestamps cannot replace a newer observation or acquire
    /// a new timestamp. An explicit nonfinite reading invalidates that signal.
    @discardableResult
    public mutating func ingest(_ sample: Sample) -> CoherentSampleSnapshot {
        prepare(at: sample.time)
        var updated = Set<String>()
        if sample.time.timeIntervalSinceReferenceDate.isFinite {
            for (id, value) in sample.values {
                let measured = sample.measurementTimes[id] ?? sample.time
                let age = sample.time.timeIntervalSince(measured)
                guard measured.timeIntervalSinceReferenceDate.isFinite,
                      age >= 0, age <= maximumAge else { continue }
                if let previous = observations[id], measured <= previous.time { continue }
                guard value.isFinite else {
                    // Retain the invalidation's timestamp until it expires, so
                    // replaying an older value cannot resurrect known-bad data.
                    observations[id] = Observation(value: .nan, time: measured)
                    continue
                }
                observations[id] = Observation(value: value, time: measured)
                updated.insert(id)
            }
        }
        return makeSnapshot(at: sample.time, updated: updated)
    }

    /// Expires context without manufacturing another observation of any signal.
    public mutating func snapshot(at time: Date) -> CoherentSampleSnapshot {
        prepare(at: time)
        return makeSnapshot(at: time, updated: [])
    }

    private mutating func prepare(at time: Date) {
        guard time.timeIntervalSinceReferenceDate.isFinite else {
            reset()
            return
        }
        if let lastEventTime, time < lastEventTime { observations.removeAll(keepingCapacity: true) }
        observations = observations.filter {
            let age = time.timeIntervalSince($0.value.time)
            return age >= 0 && age <= maximumAge
        }
        lastEventTime = time
    }

    private func makeSnapshot(at time: Date, updated: Set<String>) -> CoherentSampleSnapshot {
        let valid = observations.filter { $0.value.value.isFinite }
        return CoherentSampleSnapshot(time: time, values: valid.mapValues(\.value),
                                      measurementTimes: valid.mapValues(\.time),
                                      updatedIDs: updated, maximumAge: maximumAge)
    }
}
