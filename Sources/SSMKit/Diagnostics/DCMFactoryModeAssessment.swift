import Foundation

/// Diagnostic observations relevant to the November 2024 revision of Subaru bulletin 15-312-23R.
/// Account status, DCM sleep and dark current require separate observations.
/// https://static.nhtsa.gov/odi/tsbs/2024/MC-11010922-0001.pdf
public struct DCMFactoryModeAssessment: Equatable, Sendable {
    public static let reportID = "dcm-factory-mode"
    public static let subscriptionMeasurementID = "dcm.subscription-status"
    public static let blockID = "can-776-77E"

    public enum CurrentFaults: Equatable, Sendable {
        case unknown
        case noneReported
        case present(Int)

        /// Interpret the identified DCM's full status-mask read (19 02 FF).
        fileprivate init(_ report: UDSTroubleCodeReport?) {
            guard let report, report.reply.responseID == 0x77E else {
                self = .unknown
                return
            }
            let mask = report.statusAvailabilityMask
            // TestFailed and TestFailedThisOperationCycle are positive evidence when supported.
            // SSM's current-cycle check uses 0x02. Confirmed (0x08) alone is historical.
            let current = report.records.filter { $0.status & mask & 0x03 != 0 }
            if !current.isEmpty {
                self = .present(current.count)
            } else if mask & 0x02 != 0 && report.records.allSatisfy({ $0.status != 0 && $0.status & ~mask == 0 }) {
                self = .noneReported
            } else {
                self = .unknown
            }
        }
    }

    public enum Outcome: Equatable, Sendable {
        case incomplete
        case prerequisitesNotMet
        case externalChecksRequired
        case factoryReported
    }

    public let outcome: Outcome
    public let currentFaults: CurrentFaults
    public let rows: [DiagnosticSnapshot.Row]

    public static func evaluate(subscription: UInt8?, software: String?, troubleCodes: UDSTroubleCodeReport?)
        -> Self {
        let faults = CurrentFaults(troubleCodes)
        // Subaru 15-316-24R (September 2024), pp. 1–2, lists these Gen 1 software families.
        let gen1Software = software?.range(of: #"^DCM_(05\.00\.(10|17|22|30)(_[0-9]{8})?|06\.03\.17_20191029|06\.00\.17_20190816)\z"#,
                                           options: .regularExpression) != nil
        let outcome: Outcome
        let status: String
        let detail: String
        if subscription == 0 {
            outcome = .factoryReported
            status = "Factory reported"
            detail = "For confirmation after service, record the DCM sleep transition and read the status again."
        } else if case .present = faults {
            outcome = .prerequisitesNotMet
            status = "Current fault reported"
            detail = "Subaru requires diagnosis of current telematics trouble codes before its Factory Reset procedure."
        } else if let subscription, (1...7).contains(subscription), subscription != 2 {
            outcome = .prerequisitesNotMet
            status = "Subscription status prerequisite unmet"
            detail = "The DCM must report Unsubscribed before the bulletin procedure."
        } else if subscription != 2 || faults == .unknown || software?.isEmpty != false {
            outcome = .incomplete
            status = "DCM readings incomplete"
            detail = "Check the software identity, subscription response and supported current DTC status in this reading."
        } else {
            outcome = .externalChecksRequired
            status = "External checks required"
            detail = gen1Software
                ? "Confirm account status with the owner and measure the DCM contribution to sleeping-vehicle current."
                : "Verify the installed DCM generation, account status and measured DCM contribution to sleeping-vehicle current."
        }

        let faultValue: String
        switch faults {
        case .unknown: faultValue = "Unknown"
        case .noneReported: faultValue = "None reported in this read"
        case .present(let count): faultValue = "\(count) reported"
        }
        var rows = [
            DiagnosticSnapshot.Row(label: "Factory Mode assessment", value: status, detail: detail),
            DiagnosticSnapshot.Row(label: "Current telematics DTCs", value: faultValue)
        ]
        if gen1Software {
            rows.append(.init(label: "DCM generation", value: "Gen 1 software", detail: "Software family listed in Subaru 15-316-24R, pp. 1–2."))
        }
        if software == "DCM_06.00.17_20190816" {
            rows.append(.init(label: "Bulletin software note", value: "Investigate other causes of dark current",
                              detail: "Subaru advises that Factory Reset may not address a draw on this software revision."))
        }
        return .init(outcome: outcome, currentFaults: faults, rows: rows)
    }

    /// Portable snapshots keep the original byte in a numeric measurement regardless of display language.
    public static func subscriptionValue(in report: DiagnosticSnapshot.Report) -> UInt8? {
        guard report.section == .checks, report.id == reportID, report.block?.id == blockID else { return nil }
        let rows = report.rows.filter { $0.measurement?.id == subscriptionMeasurementID }
        guard rows.count == 1, let row = rows.first, let measurement = row.measurement,
              row.block == nil || row.block?.id == blockID, measurement.unit == "status" else { return nil }
        return UInt8(exactly: measurement.value)
    }
}
