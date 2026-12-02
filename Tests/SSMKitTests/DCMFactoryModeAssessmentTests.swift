import Foundation
import Testing
@testable import SSMKit

@Suite struct DCMFactoryModeAssessmentTests {
    private func codes(_ mask: UInt8, _ statuses: [UInt8]) -> UDSTroubleCodeReport {
        let records = statuses.enumerated().map { UDSTroubleCodeRecord(code: UInt32($0.offset + 1), status: $0.element) }
        return .init(reply: .init(responseID: 0x77E, payload: [0x59, 0x02, mask]),
                     statusAvailabilityMask: mask, records: records)
    }

    @Test func historicalRecordsCanCoexistWithNoCurrentFlag() {
        let assessment = DCMFactoryModeAssessment.evaluate(subscription: 2, software: "test", troubleCodes: codes(0x0A, [8, 8]))
        #expect(assessment.outcome == .externalChecksRequired)
        #expect(assessment.currentFaults == .noneReported)
    }

    @Test func identifiesDocumentedGen1SoftwareWithoutInferringAResetOrMeasuredDraw() {
        for (software, identified) in [("DCM_05.00.22_20160101", true), ("DCM_05.00.22", true),
                                       ("DCM_05.00.220_20160101", false), ("DCM_05.00.22_demo", false)] {
            let result = DCMFactoryModeAssessment.evaluate(subscription: 2, software: software,
                                                            troubleCodes: codes(0x0A, [8]))
            #expect(result.outcome == .externalChecksRequired)
            #expect(result.rows.contains { $0.label == "DCM generation" && $0.value == "Gen 1 software" } == identified)
        }
    }

    @Test func incompleteOrUnsupportedDataNeverQualifies() {
        for report in [nil, codes(8, []), codes(8, [8]), codes(0x0A, [0]), codes(0x0A, [0x01])] {
            let result = DCMFactoryModeAssessment.evaluate(subscription: 2, software: "test", troubleCodes: report)
            #expect(result.outcome == .incomplete)
            #expect(result.currentFaults == .unknown)
        }
        for value: UInt8? in [nil, 255] {
            #expect(DCMFactoryModeAssessment.evaluate(subscription: value, software: "test",
                                                       troubleCodes: codes(0x0A, [])).outcome == .incomplete)
        }
        #expect(DCMFactoryModeAssessment.evaluate(subscription: 2, software: nil,
                                                  troubleCodes: codes(0x0A, [])).outcome == .incomplete)
    }

    @Test func currentFaultOrOtherKnownSubscriptionBlocksPrerequisites() {
        for code in [codes(0x0A, [8, 10]), codes(1, [1])] {
            let assessment = DCMFactoryModeAssessment.evaluate(subscription: 2, software: "test", troubleCodes: code)
            #expect(assessment.currentFaults == .present(1))
            #expect(assessment.outcome == .prerequisitesNotMet)
        }
        #expect(DCMFactoryModeAssessment.evaluate(subscription: 3, software: "test",
                                                  troubleCodes: nil).outcome == .prerequisitesNotMet)
    }

    @Test func observedFactoryDoesNotCertifyThatTheDCMSlept() {
        let result = DCMFactoryModeAssessment.evaluate(subscription: 0, software: nil, troubleCodes: nil)
        #expect(result.outcome == .factoryReported)
        #expect(result.rows.contains { $0.detail?.contains("sleep") == true })
    }

    @Test func bulletinSoftwareExceptionStaysVisible() {
        let result = DCMFactoryModeAssessment.evaluate(subscription: 2, software: "DCM_06.00.17_20190816",
                                                       troubleCodes: codes(0x0A, []))
        #expect(result.outcome == .externalChecksRequired)
        #expect(result.rows.contains { $0.label == "Bulletin software note" })
    }

    @Test func offlineComparisonUsesOneExactStatusMeasurementFromTheDCM() {
        let measurementID = DCMFactoryModeAssessment.subscriptionMeasurementID
        func report(_ values: [Double], unit: String = "status", reportID: String = DCMFactoryModeAssessment.reportID,
                    block: String = "can-776-77E") -> DiagnosticSnapshot.Report {
            let rows = values.map { value in
                DiagnosticSnapshot.Row(label: "Translated", value: "Display",
                                       measurement: .init(id: measurementID, value: value, unit: unit))
            }
            return .init(id: reportID, section: .checks, title: "Localized", rows: rows,
                         block: .init(id: block, name: "Telematics"))
        }
        #expect(DCMFactoryModeAssessment.subscriptionValue(in: report([0])) == 0)
        for invalid in [report([]), report([0, 2]), report([0.5]), report([0], unit: "V"),
                        report([2], reportID: "other"), report([0], block: "engine")] {
            #expect(DCMFactoryModeAssessment.subscriptionValue(in: invalid) == nil)
        }
    }
}
