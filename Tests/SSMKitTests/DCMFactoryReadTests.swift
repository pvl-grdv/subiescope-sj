import Foundation
import Testing
@testable import SSMKit

@Suite struct DCMFactoryReadTests {
    private var check: DCMFactoryModeCheck {
        .init(index: 0, target: .init(endpoint: .init(requestID: 0x776, responseID: 0x77E),
                                      candidates: [.init(index: 0, parameters: "demo", codes: "demo", patterns: [])]),
              identityPrefix: 0xA5, subscriptionLabels: [2: "Unsubscribed"], codeLabels: [:])
    }
    private func reply(_ bytes: [UInt8], address: UInt32 = 0x77E) -> DiagnosticReply {
        .init(responseID: address, payload: bytes)
    }

    @Test func boundedReadRetainsOnlyPositiveSubscriptionAndAllCodeEvidence() throws {
        var run = check
        #expect(run.nextRequest == [0x22, 0xF1, 0x00])
        _ = run.receive(reply([0x62, 0xF1, 0x00, 0xA5, 1, 2]))
        #expect(run.nextRequest == [0x22, 0xF1, 0x89])
        _ = run.receive(reply([0x62, 0xF1, 0x89] + Array("TEST_VERSION".utf8)))
        #expect(run.nextRequest == [0x22, 0x10, 0x32])
        let statusReply = reply([0x62, 0x10, 0x32, 2])
        _ = run.receive(statusReply)
        #expect(run.nextRequest == [0x19, 0x02, 0xFF])
        let report = run.receive(reply([0x59, 0x02, 0x0A, 0, 0xC0, 0x73, 8, 0xF0, 0, 2, 8]))
        #expect(run.nextRequest == [0x22, 0x02, 0x06])
        #expect(report.rows.contains { $0.measurement?.id == DCMFactoryModeAssessment.subscriptionMeasurementID && $0.measurement?.value == 2 })
        #expect(report.rows.contains { $0.measurement?.measuredAt == statusReply.receivedAt })
        #expect(report.rows.contains { $0.label == "U0073" })
        #expect(report.rows.contains { $0.label == "F00002" })
        #expect(report.rows.contains { $0.detail?.contains("59 02 0A 00 C0 73 08 F0 00 02 08") == true })
    }

    @Test func mismatchedRejectedAndWrongRouteIdentitiesStopFurtherReads() {
        for input in [reply([0x62, 0xF1, 0, 0xB5, 0, 0]), reply([0x7F, 0x22, 0x31]),
                      reply([0x62, 0xF1, 0, 0xA5, 0, 0], address: 0x7E8)] {
            var run = check
            let report = run.receive(input)
            #expect(run.nextRequest == nil)
            #expect(report.note != nil)
            #expect(report.rows.allSatisfy { $0.measurement == nil })
        }
    }

    @Test func menuSupportRequiresTwoScopedPositiveReadsAndKeepsTheOriginalResponse() throws {
        func afterStandardReads() -> DCMFactoryModeCheck {
            var run = check
            for bytes: [UInt8] in [[0x62, 0xF1, 0, 0xA5, 1, 2], [0x62, 0xF1, 0x89, 0x41],
                                   [0x62, 0x10, 0x32, 2], [0x59, 0x02, 0x0A]] {
                _ = run.receive(reply(bytes))
            }
            return run
        }
        for (first, second, expected): ([UInt8], [UInt8], String) in [
            ([0x62, 2, 6, 0x83], [0x62, 0x10, 0x20, 1, 2, 0x44, 8], "Both conditions met"),
            ([0x62, 2, 6, 1], [0x62, 0x10, 0x20, 1, 2, 0x44, 8], "Condition not met"),
            ([0x62, 2, 6, 0x80], [0x62, 0x10, 0x20, 0, 0x40, 0, 0], "Condition not met"),
            ([0x7F, 0x22, 0x31], [0x62, 0x10, 0x20, 0, 0, 0x40, 0], "Unknown"),
            ([0x62, 2, 6, 0x80], [0x62, 0x10, 0x20, 0, 0, 0x40], "Unknown"),
            ([0x62, 2, 6, 0x80], [0x62, 0x10, 0x32, 0], "Unknown")
        ] {
            var run = afterStandardReads()
            try #require(run.nextRequest == [0x22, 2, 6])
            _ = run.receive(reply(first))
            try #require(run.nextRequest == [0x22, 0x10, 0x20])
            let report = run.receive(reply(second))
            #expect(run.nextRequest == nil)
            #expect(report.rows.contains { $0.label == "SSM4 Set FactoryMode menu" && $0.value == expected })
            #expect(report.rows.contains { $0.detail?.contains(second.map { String(format: "%02X", $0) }.joined(separator: " ")) == true })
            #expect(DCMFactoryModeAssessment.subscriptionValue(in: report) == 2)
        }
    }

    @Test func rejectedStatusCanRetainSubsequentCodesButNeverManufacturesAStatus() {
        var run = check
        _ = run.receive(reply([0x62, 0xF1, 0, 0xA5, 1, 2]))
        _ = run.receive(reply([0x7F, 0x22, 0x31]))
        _ = run.receive(reply([0x7F, 0x22, 0x31]))
        #expect(run.nextRequest == [0x19, 0x02, 0xFF])
        let report = run.receive(reply([0x59, 0x02, 0x0A]))
        #expect(report.rows.allSatisfy { $0.measurement == nil })
        #expect(report.rows.filter { $0.detail?.contains("7F 22 31") == true }.count == 2)
    }
}
