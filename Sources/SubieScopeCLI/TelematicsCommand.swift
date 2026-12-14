import Foundation
import SSMKit

/// Compare the DCM observations recorded in two snapshots without opening a transport.
enum TelematicsCommand {
    private static let help = """
    usage: subiescope-cli telematics compare BEFORE.json AFTER.json [--sleep-observed] [--dark-current-ma MA] [--json]
      Compare the subscription status in two Telematics checks for the same vehicle.
      Record observed sleep and an independently measured post-service draw when available.
    """

    private struct Observation: Encodable {
        let capturedAt: String
        let vehicle: String
        let statusByte: UInt8
        let status: String
        let reportNote: String?
    }

    private struct Comparison: Encodable {
        let before: Observation
        let after: Observation
        let vinMatch: Bool?
        let sleepObservedByOperator: Bool?
        let measuredDarkCurrentMA: Double?
    }

    private static func read(_ path: String) throws -> (DiagnosticSnapshot.Vehicle, Date, Observation) {
        let snapshot = try DiagnosticSnapshot.load(from: URL(fileURLWithPath: path))
        let reports = snapshot.reports.filter {
            $0.section == .checks && $0.block?.id == DCMFactoryModeAssessment.blockID && $0.id == DCMFactoryModeAssessment.reportID
        }
        guard reports.count == 1, let report = reports.first,
              let raw = DCMFactoryModeAssessment.subscriptionValue(in: report) else {
            fail("\(path) requires one Telematics check with a valid measured DCM subscription status.")
        }
        guard let row = report.rows.first(where: { $0.measurement?.id == DCMFactoryModeAssessment.subscriptionMeasurementID }),
              let measuredAt = row.measurement?.measuredAt else {
            fail("The DCM report lacks the observation time for the subscription status.")
        }
        // For this DCM profile the measured value is authoritative. Snapshot
        // display text may have been localized, edited or copied from a different reading.
        let label: String
        switch raw {
        case 0: label = "Factory"
        case 1: label = "Communication check"
        case 2: label = "Unsubscribed"
        case 3: label = "Subscribed"
        case 4: label = "Restricted"
        case 5: label = "Normal"
        case 6: label = "eCall off"
        case 7: label = "eCall on"
        default: label = "Unknown"
        }
        let observation = Observation(capturedAt: DiagnosticSnapshot.timestampString(for: measuredAt),
                                      vehicle: snapshot.vehicle.displayName, statusByte: raw, status: label,
                                      reportNote: report.note)
        return (snapshot.vehicle, measuredAt, observation)
    }

    static func run(_ args: [String]) throws {
        if args == ["--help"] || args == ["help"] {
            print(help)
            return
        }
        guard args.first == "compare", args.count >= 3 else { fail(help) }
        var json = false
        var sleepObserved: Bool?
        var current: Double?
        var options = args.dropFirst(3)
        while let option = options.popFirst() {
            switch option {
            case "--json" where !json: json = true
            case "--sleep-observed" where sleepObserved == nil: sleepObserved = true
            case "--dark-current-ma" where current == nil:
                guard let arg = options.popFirst(), let value = Double(arg), value.isFinite, value >= 0 else {
                    fail("--dark-current-ma requires a nonnegative, finite measurement in milliamps.")
                }
                current = value
            default: fail(help)
            }
        }
        let (firstCar, firstTime, first) = try read(args[1])
        let (secondCar, secondTime, second) = try read(args[2])
        guard secondTime > firstTime else { fail("The second DCM check must be newer than the first.") }
        var vinMatch: Bool?
        if let a = firstCar.vin?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty,
           let b = secondCar.vin?.trimmingCharacters(in: .whitespacesAndNewlines), !b.isEmpty {
            guard a.caseInsensitiveCompare(b) == .orderedSame else { fail("The two snapshots have different VINs.") }
            vinMatch = true
        }
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let comparison = Comparison(before: first, after: second, vinMatch: vinMatch,
                                        sleepObservedByOperator: sleepObserved, measuredDarkCurrentMA: current)
            print(String(decoding: try encoder.encode(comparison), as: UTF8.self))
        } else {
            print("Before  \(first.capturedAt)  \(first.vehicle)  \(first.status) (\(first.statusByte))")
            if let note = first.reportNote { print("Before report: \(note)") }
            print("After   \(second.capturedAt)  \(second.vehicle)  \(second.status) (\(second.statusByte))")
            if let note = second.reportNote { print("After report: \(note)") }
            if vinMatch == nil { print("Vehicle match requires confirmation. At least one snapshot lacks a VIN.") }
            print("DCM sleep: " + (sleepObserved == true ? "observed by operator" : "unrecorded"))
            if let current { print("Post-service dark current (operator measurement): \(current) mA") }
        }
    }
}
