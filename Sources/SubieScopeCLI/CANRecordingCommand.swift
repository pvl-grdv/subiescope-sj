import Foundation
import SSMKit

extension RecordingCommand {
    enum CANSelection: String {
        case thermal, brakes

        var usage: String { "subiescope-cli recording \(rawValue) FILE [--json | --csv]" }

        func unit(for series: CANSignalSeries) -> String? {
            guard !series.isExtended, !series.points.isEmpty else { return nil }
            let field = (series.messageID, series.signal.name)
            switch self {
            case .thermal:
                switch field {
                case (0x140, "Engine_RPM"), (0x149, "TCM_Requested_RPM"): return "rpm"
                case (0x360, "Oil_Temp"), (0x360, "Coolant_Temp"), (0x368, "CVTF_Temp"): return "°C"
                case (0x360, "Cold_Shift_Request"), (0x368, "AT_OIL_TEMP_Command"): return "0/1"
                case (0x0D4, "FL"), (0x0D4, "FR"), (0x0D4, "RL"), (0x0D4, "RR"): return "km/h"
                default: return nil
                }
            case .brakes:
                switch field {
                case (0x0D3, "Brake_Light"), (0x0D3, "Brake_Cruise_On"), (0x0D3, "Brake_Pedal_On"): return "0/1"
                case (0x0D1, "Brake_Pedal"), (0x0D3, "COUNTER"), (0x0D3, "Speed_Counter"),
                     (0x150, "Brake_Pressure_Right"), (0x150, "Brake_Pressure_Left"): return "raw"
                default: return nil
                }
            }
        }
    }

    private struct ObservedSeries {
        let series: CANSignalSeries
        let unit: String

        var canID: String { String(format: "0x%03X", series.messageID) }
    }

    private struct SignalRange: Encodable {
        let interface: String
        let canID: String
        let signal: String
        let unit: String
        var samples: Int
        var minimum: Double
        var minimumTimestamp: String
        var maximum: Double
        var maximumTimestamp: String

        init?(_ channel: ObservedSeries) {
            let series = channel.series
            guard let first = series.points.first else { return nil }
            var low = first, high = first
            for point in series.points.dropFirst() {
                if point.value < low.value { low = point }
                if point.value > high.value { high = point }
            }
            interface = series.interface
            canID = channel.canID
            signal = series.signal.name
            unit = channel.unit
            samples = series.points.count
            minimum = low.value
            minimumTimestamp = low.timestampText
            maximum = high.value
            maximumTimestamp = high.timestampText
        }

        mutating func merge(_ other: SignalRange) {
            samples += other.samples
            if other.minimum < minimum || (other.minimum == minimum && earlier(other.minimumTimestamp, than: minimumTimestamp)) {
                minimum = other.minimum
                minimumTimestamp = other.minimumTimestamp
            }
            if other.maximum > maximum || (other.maximum == maximum && earlier(other.maximumTimestamp, than: maximumTimestamp)) {
                maximum = other.maximum
                maximumTimestamp = other.maximumTimestamp
            }
        }

        private func earlier(_ timestamp: String, than other: String) -> Bool {
            guard timestamp != other,
                  let lhs = Decimal(string: timestamp, locale: Locale(identifier: "en_US_POSIX")),
                  let rhs = Decimal(string: other, locale: Locale(identifier: "en_US_POSIX")) else { return false }
            return lhs < rhs
        }
    }

    private struct CANScan {
        var framesRead = 0
        var malformedLines = 0
        var unsupportedFrames = 0
        var dlcMismatchFrames = 0
        var windows = 0
        private var bounds: ClosedRange<Decimal>?
        private var windowDuration = 0.0

        var duration: Double {
            guard windows > 1, let bounds else { return windowDuration }
            return NSDecimalNumber(decimal: bounds.upperBound - bounds.lowerBound).doubleValue
        }

        mutating func include(_ recording: CANRecording) {
            let stats = recording.statistics
            framesRead += stats.framesRead
            malformedLines += stats.malformedLines
            unsupportedFrames += stats.unsupportedFrames
            dlcMismatchFrames += stats.dlcMismatchFrames
            windows += 1
            windowDuration = recording.duration
            if let window = recording.exactTimeBounds {
                if let bounds {
                    self.bounds = min(bounds.lowerBound, window.lowerBound)...max(bounds.upperBound, window.upperBound)
                } else {
                    bounds = window
                }
            }
        }
    }

    private struct CANSummary: Encodable {
        let profileID: String
        let framesRead: Int
        let durationSeconds: Double
        let malformedLines: Int
        let unsupportedFrames: Int
        let dlcMismatchFrames: Int
        let channels: [SignalRange]
    }

    static func runCAN(_ arguments: ArraySlice<String>, selection: CANSelection) throws {
        if arguments.elementsEqual(["--help"]) {
            print(selection.usage)
            print("Read a classic candump file. --csv writes one row per observed signal with its original timestamp.")
            return
        }
        guard let path = arguments.first, !path.isEmpty, !path.hasPrefix("--") else { fail(selection.usage) }
        let flags = Array(arguments.dropFirst())
        guard flags.isEmpty || flags == ["--json"] || flags == ["--csv"] else { fail(selection.usage) }

        let url = URL(fileURLWithPath: path)
        let profile = try CANProfile.foresterSJ()
        let csv = flags == ["--csv"]
        var start = CANLogPosition.beginning
        var scan = CANScan()
        var rangesByID = [String: SignalRange]()
        var wroteCSVHeader = false
        while true {
            let recording = try CANLogImporter.read(from: url, profile: profile, startAt: start)
            scan.include(recording)
            let channels = recording.series.compactMap { series in
                selection.unit(for: series).map { ObservedSeries(series: series, unit: $0) }
            }
            if csv {
                if !channels.isEmpty {
                    if !wroteCSVHeader {
                        print("timestamp,source_line,interface,can_id,signal,unit,value")
                        wroteCSVHeader = true
                    }
                    printCANCSV(channels)
                }
            } else {
                for channel in channels {
                    guard let range = SignalRange(channel) else { continue }
                    let id = channel.series.id
                    if rangesByID[id] == nil { rangesByID[id] = range }
                    else { rangesByID[id]?.merge(range) }
                }
            }
            guard recording.isTruncated else { break }
            guard let next = recording.nextPosition else {
                let limits = recording.truncationReasons.map(\.rawValue).joined(separator: ", ")
                fail("CAN import could not continue at source line \(recording.endPosition.precedingLines) (\(limits)).")
            }
            start = next
        }
        let skipped = "\(scan.malformedLines) malformed lines, \(scan.unsupportedFrames) unsupported frames, \(scan.dlcMismatchFrames) frames with unexpected length"
        guard wroteCSVHeader || !rangesByID.isEmpty else {
            fail("no matching Forester SJ \(selection.rawValue) signals in \(scan.framesRead) CAN frames (\(skipped)). Expected timestamped classic candump.")
        }
        if scan.malformedLines + scan.unsupportedFrames + scan.dlcMismatchFrames > 0 {
            FileHandle.standardError.write(Data("Skipped \(skipped).\n".utf8))
        }
        if csv { return }
        let ranges = rangesByID.sorted(by: { $0.key < $1.key }).map(\.value)
        if flags == ["--json"] {
            try printJSON(CANSummary(profileID: profile.id, framesRead: scan.framesRead,
                                         durationSeconds: scan.duration, malformedLines: scan.malformedLines,
                                         unsupportedFrames: scan.unsupportedFrames, dlcMismatchFrames: scan.dlcMismatchFrames,
                                         channels: ranges))
        } else {
            print("\(scan.framesRead) CAN frames in \(scan.duration) s")
            print("Interface\tCAN ID\tSignal\tUnit\tSamples\tMin\tFirst min at\tMax\tFirst max at")
            for row in ranges {
                print("\(row.interface)\t\(row.canID)\t\(row.signal)\t\(row.unit)\t\(row.samples)\t\(row.minimum)\t\(row.minimumTimestamp)\t\(row.maximum)\t\(row.maximumTimestamp)")
            }
        }
    }

    private static func printCANCSV(_ channels: [ObservedSeries]) {
        // Keep indexes into the bounded import. Source line breaks ties when timestamps repeat.
        var indexes: [(channel: Int, point: Int)] = []
        for (index, channel) in channels.enumerated() {
            indexes.append(contentsOf: channel.series.points.indices.map { (index, $0) })
        }
        indexes.sort { lhs, rhs in
            let left = channels[lhs.channel].series.points[lhs.point]
            let right = channels[rhs.channel].series.points[rhs.point]
            if left.time != right.time { return left.time < right.time }
            // Very long recordings can have distinct nanosecond stamps at the same Double elapsed time.
            if left.timestampText != right.timestampText,
               let leftStamp = Decimal(string: left.timestampText, locale: Locale(identifier: "en_US_POSIX")),
               let rightStamp = Decimal(string: right.timestampText, locale: Locale(identifier: "en_US_POSIX")),
               leftStamp != rightStamp { return leftStamp < rightStamp }
            if left.sourceLine != right.sourceLine { return left.sourceLine < right.sourceLine }
            return lhs.channel < rhs.channel
        }
        for index in indexes {
            let channel = channels[index.channel]
            let point = channel.series.points[index.point]
            print("\(point.timestampText),\(point.sourceLine),\(channel.series.interface),\(channel.canID),\(channel.series.signal.name),\(channel.unit),\(point.value)")
        }
    }
}
