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

    @Test func regionalCatalogAddsOnlyVerifiedMonitorChannelsToTheSnapshot() throws {
        guard let source = ProcessInfo.processInfo.environment["SSM4_TEST_SOURCE"] else { return }
        let installation = try SSM4Installation(sourceURL: URL(fileURLWithPath: source))
        let profile = try #require(installation.preferredProfile)
        for language in SSM4Installation.LabelLanguage.allCases {
            let catalog = try installation.catalog(for: profile.id, language: language)
            var run = try #require(catalog.dcmFactoryModeCheck)
            let set = try #require(catalog.foresterSJReadSets.first { $0.family == "12536" })
            for data: [UInt8] in [[0x62, 0xF1, 0, 0x15, 1, 2], [0x62, 0xF1, 0x89, 65],
                                   [0x62, 0x10, 0x32, 2], [0x59, 2, 10],
                                   [0x62, 2, 6, 0], [0x62, 0x10, 0x20, 0, 0, 0, 0]] {
                _ = run.receive(reply(data))
            }
            try #require(run.nextRequest == set.reads.first?.definition.request)
            _ = run.receive(reply([0x62, 0x10, 0x22, 0]))
            try #require(run.nextRequest == set.reads.last?.definition.request)
            let voltage = reply([0x62, 0x10, 0x33, 180])
            let result = run.receive(voltage)
            let samples = result.rows.compactMap(\.measurement)
            #expect(samples.map(\.unit) == ["status", "%", "V"])
            let expected = try set.reads[1].decode(voltage).value
            #expect(samples.last?.value == expected)
            #expect(run.nextRequest == nil)
            #expect(result.note == nil)
        }
    }

    private func monitor(_ low: UInt8, endpoint: DiagnosticEndpoint? = nil) -> SSM4FactoryRead {
        let route = endpoint ?? check.target.endpoint
        let unit = low == 0x22 ? "%" : "V"
        return .init(endpoint: route, definition: .init(
            id: "test.\(low)", name: unit, protocolName: "subaru-fhican-on-isotp",
            requestAddress: route.requestID, responseAddress: route.responseID,
            request: [0x22, 0x10, low], responsePrefix: [0x62, 0x10, low],
            signals: [.init(id: "v", name: unit, bitWidth: 8, unit: unit, maximum: low == 0x22 ? 100 : nil,
                            nullBounds: .init(atOrAbove: 255))], exactDataLength: 1,
            provenance: [.init(sourceURL: "test://monitor", license: "fixture", attribution: "Test")]))
    }

    private func finishedMenu(_ monitors: [SSM4FactoryRead]) -> DCMFactoryModeCheck {
        var run = DCMFactoryModeCheck(index: 0, target: check.target, identityPrefix: 0xA5,
                                      subscriptionLabels: [2: "Unsubscribed"], codeLabels: [:], monitorReads: monitors)
        for data: [UInt8] in [[0x62, 0xF1, 0, 0xA5, 1, 2], [0x62, 0xF1, 0x89, 65],
                               [0x62, 0x10, 0x32, 2], [0x59, 2, 10],
                               [0x62, 2, 6, 0x80], [0x62, 0x10, 0x20, 0, 0, 0x40, 0]] {
            _ = run.receive(reply(data))
        }
        return run
    }

    @Test func unqualifiedMonitorPairLeavesTheSixReadPlanIntact() {
        let signal = monitor(0x22), supply = monitor(0x33)
        for pair in [[signal], [signal, signal], [supply, signal], [signal, monitor(0x33, endpoint: .engine)]] {
            let run = finishedMenu(pair)
            #expect(!run.includesSignalAndVoltage)
            #expect(run.nextRequest == nil)
        }
    }

    @Test func nullSupplyNeverBecomesZeroAndRealZeroSignalKeepsItsOwnClock() throws {
        var run = finishedMenu([monitor(0x22), monitor(0x33)])
        try #require(run.includesSignalAndVoltage)
        let signal = reply([0x62, 0x10, 0x22, 0])
        let partial = run.receive(signal)
        #expect(partial.note != nil)
        let result = run.receive(reply([0x62, 0x10, 0x33, 0xFF]))
        let values = result.rows.compactMap(\.measurement)
        #expect(values.map(\.unit) == ["status", "%"])
        #expect(values.last?.value == 0)
        #expect(values.last?.measuredAt == signal.receivedAt)
        #expect(result.rows.contains { $0.value == "No reading" && $0.detail?.contains("62 10 33 FF") == true })
        #expect(run.nextRequest == nil)
    }

    @Test func rejectedMonitorReadIsNotRetriedAndMalformedDataStopsThePlan() {
        let base = finishedMenu([monitor(0x22), monitor(0x33)])
        for invalid in [reply([0x62, 0x10, 0x22, 101]), reply([0x62, 0x10, 0x22]),
                        reply([0x62, 0x10, 0x22, 0], address: 0x7E8), reply([0x62, 0x10, 0x33, 11])] {
            var run = base
            let result = run.receive(invalid)
            #expect(run.nextRequest == nil)
            #expect(result.note != nil)
            #expect(result.rows.compactMap(\.measurement).map(\.unit) == ["status"])
        }
        var run = base
        _ = run.receive(reply([0x7F, 0x22, 0x31]))
        #expect(run.nextRequest == [0x22, 0x10, 0x33])
        let final = run.receive(reply([0x62, 0x10, 0x33, 12]))
        #expect(final.note != nil)
        #expect(final.rows.compactMap(\.measurement).map(\.unit) == ["status", "V"])
        #expect(run.nextRequest == nil)
    }
}
