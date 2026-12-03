import Foundation

public struct CANObservation: Sendable, Equatable {
    /// Seconds relative to the earliest timestamp in the retained recording, not an interpolated sample grid.
    public let time: TimeInterval
    public let timestamp: TimeInterval
    /// Original decimal text, preserving timestamp precision independently of Double's epoch rounding.
    public let timestampText: String
    /// One-based original line, also providing deterministic order for repeated timestamps.
    public let sourceLine: Int
    public let rawBits: UInt64
    public let rawValue: Double
    public let value: Double
    public let enumLabel: String?
    public let isOutsideDeclaredRange: Bool
}

public struct CANSignalSnapshot: Sendable, Equatable, Identifiable {
    public var id: String { seriesID }
    public let seriesID: String
    public let observation: CANObservation
    public let age: TimeInterval

    /// A recorded gauge holds the latest valid observation only within its freshness window.
    public func gaugeValue(maximumAge: TimeInterval) -> Double? {
        guard age <= maximumAge, observation.value.isFinite, !observation.isOutsideDeclaredRange else { return nil }
        return observation.value
    }
}

public struct CANSignalSeries: Sendable, Equatable, Identifiable {
    public let id: String
    public let interface: String
    public let messageID: UInt32
    public let isExtended: Bool
    public let messageName: String
    public let signal: CANSignalDefinition
    /// All retained observations, ordered by timestamp then original input order. No forward fill or decimation.
    public let points: [CANObservation]

    public func snapshot(at elapsedSeconds: TimeInterval) -> CANSignalSnapshot? {
        guard elapsedSeconds.isFinite else { return nil }
        let end = observationBoundary(at: elapsedSeconds, includingEqual: true)
        guard end > 0 else { return nil }
        let point = points[end - 1]
        return CANSignalSnapshot(seriesID: id, observation: point, age: elapsedSeconds - point.time)
    }

    /// Move to the nearest distinct observation time on the requested side of the playhead.
    public func adjacentObservationTime(to elapsedSeconds: TimeInterval, forward: Bool) -> TimeInterval? {
        guard elapsedSeconds.isFinite else { return nil }
        let boundary = observationBoundary(at: elapsedSeconds, includingEqual: forward)
        let index = forward ? boundary : boundary - 1
        return points.indices.contains(index) ? points[index].time : nil
    }

    private func observationBoundary(at time: TimeInterval, includingEqual: Bool) -> Int {
        var low = 0, high = points.count
        while low < high {
            let middle = low + (high - low) / 2
            let candidate = points[middle].time
            if candidate < time || (includingEqual && candidate == time) {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low
    }
}

public struct CANInventoryEntry: Sendable, Equatable, Identifiable {
    public let id: String
    public let interface: String
    public let messageID: UInt32
    public let isExtended: Bool
    public let actualDLC: Int
    public let expectedDLC: Int?
    public let shortDLC: Int?
    public let messageName: String?
    public var count: Int
    public var examplePayloads: [String]
}

/// A complete-line boundary in the same unchanged recording.
public struct CANLogPosition: Sendable, Equatable {
    let byteOffset: Int
    public let precedingLines: Int

    public static let beginning = Self(byteOffset: 0, precedingLines: 0)
}

public struct CANRawFrameObservation: Sendable, Equatable, Identifiable {
    public let frame: CANFrame
    public let timestampText: String
    public let sourceLine: Int
    public var id: Int { sourceLine }
    public var payloadHex: String { frame.payload.map { String(format: "%02X", $0) }.joined() }
}

public struct CANRawFramePage: Sendable, Equatable {
    public let frames: [CANRawFrameObservation]
    public let nextPosition: CANLogPosition?
}

public enum CANImportLimit: String, Sendable, Codable, CaseIterable {
    case frameLimit, inputByteLimit, observationLimit, seriesLimit, inventoryLimit
}

public struct CANImportLimits: Sendable {
    public let maximumFrames: Int
    public let maximumInputBytes: Int
    public let maximumObservations: Int
    public let maximumSeries: Int
    public let maximumInventoryEntries: Int
    public let maximumLineBytes: Int
    public let maximumExamplesPerEntry: Int
    public let chunkSize: Int

    public init(maximumFrames: Int = 250_000, maximumInputBytes: Int = 64 * 1024 * 1024,
                maximumObservations: Int = 500_000, maximumSeries: Int = 512,
                maximumInventoryEntries: Int = 1024, maximumLineBytes: Int = 512,
                maximumExamplesPerEntry: Int = 3, chunkSize: Int = 64 * 1024) {
        self.maximumFrames = maximumFrames; self.maximumInputBytes = maximumInputBytes
        self.maximumObservations = maximumObservations; self.maximumSeries = maximumSeries
        self.maximumInventoryEntries = maximumInventoryEntries; self.maximumLineBytes = maximumLineBytes
        self.maximumExamplesPerEntry = maximumExamplesPerEntry; self.chunkSize = chunkSize
    }

    func validate() throws {
        guard maximumFrames > 0, maximumInputBytes > 0, maximumObservations > 0,
              maximumSeries > 0, maximumInventoryEntries > 0, maximumLineBytes > 0,
              maximumExamplesPerEntry > 0, chunkSize > 0 else {
            throw CANImportError.invalidLimits
        }
    }
}

public struct CANImportStatistics: Sendable, Equatable {
    public internal(set) var linesRead = 0
    /// Complete admitted classic CAN data frames, including unknown IDs and mismatching DLCs.
    public internal(set) var framesRead = 0
    public internal(set) var decodedFrames = 0
    public internal(set) var unknownIDFrames = 0
    public internal(set) var dlcMismatchFrames = 0
    public internal(set) var malformedLines = 0
    public internal(set) var unsupportedFrames = 0
    public internal(set) var timestampReversals = 0
    /// Bytes processed from the input prefix; the reader may have fetched one additional bounded chunk.
    public internal(set) var bytesRead = 0
    public internal(set) var observations = 0
    public internal(set) var outOfRangeObservations = 0
    /// Core replay never removes points. A view may independently reduce plotted points.
    public let plotPointsRemoved = 0
}

public struct CANRecording: Sendable, Equatable {
    public let sourceName: String
    public let profile: CANProfile
    public let startTimestamp: TimeInterval?
    public let endTimestamp: TimeInterval?
    package let exactTimeBounds: ClosedRange<Decimal>?
    public let duration: TimeInterval
    public let series: [CANSignalSeries]
    public let inventory: [CANInventoryEntry]
    public let statistics: CANImportStatistics
    public let truncationReasons: [CANImportLimit]
    public let startPosition: CANLogPosition
    public let endPosition: CANLogPosition
    public var isTruncated: Bool { !truncationReasons.isEmpty }
    public var nextPosition: CANLogPosition? { isTruncated && endPosition != startPosition ? endPosition : nil }

    public func snapshot(at elapsedSeconds: TimeInterval) -> [CANSignalSnapshot] {
        series.compactMap { $0.snapshot(at: elapsedSeconds) }
    }
}
