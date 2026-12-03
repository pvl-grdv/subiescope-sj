import Foundation
import Testing
@testable import SSMKit

@Suite("Native packet OBD client (synthetic transport)")
struct DiagnosticOBDClientTests {
    private func make(_ responses: [Result<DiagnosticReply, DiagnosticTransportError>],
                      interval: TimeInterval = 0) throws -> (DiagnosticOBDClient, RecordingDiagnosticTransport) {
        let transport = RecordingDiagnosticTransport(responses: responses)
        let client = DiagnosticOBDClient(transport: transport, minimumRequestInterval: interval)
        try client.start()
        return (client, transport)
    }

    private func reply(_ bytes: [UInt8], address: UInt32 = 0x7E8,
                       time: TimeInterval = 1_000) -> Result<DiagnosticReply, DiagnosticTransportError> {
        .success(DiagnosticReply(responseID: address, payload: bytes,
                                 receivedAt: Date(timeIntervalSince1970: time)))
    }

    @Test func factoryGroupUsesOneExchangeAndTracksReorderedDIDsByIdentifier() throws {
        let reads = [SSM4FactoryRead.chargingFixture(0x1321), .chargingFixture(0x10B2), .chargingFixture(0x1322)]
        let (client, transport) = try make([reply([
            0x62, 0x10, 0xB2, 0x32, 0x13, 0x22, 0x00, 0x1E, 0x70, 0xF8, 0x13, 0x21, 0x32, 0xC8
        ])])
        let response = try SSM4FactoryRead.sampleGroup(reads, using: client)
        let sample = try #require(response)
        #expect(sample.time == Date(timeIntervalSince1970: 1_000))
        #expect(sample.values[reads[0].id] == 13)
        #expect(sample.values[reads[1].id] == 50)
        #expect(sample.values[reads[2].id] == -5)
        #expect(transport.requests.map(\.payload) == [[0x22, 0x13, 0x21, 0x10, 0xB2, 0x13, 0x22]])
        #expect(transport.requests.first?.endpoint == .engine)
    }

    @Test(arguments: [[UInt8(0x7F), 0x22, 0x13], [UInt8(0x7F), 0x22, 0x14],
                      [UInt8(0x7F), 0x22, 0x31], [UInt8(0x62), 0x10, 0xB2, 0x47]])
    func explicitGroupRefusalOrMissingDIDDoesNotPublishPartialValues(payload: [UInt8]) throws {
        let reads = [SSM4FactoryRead.chargingFixture(0x1321), .chargingFixture(0x10B2)]
        let (client, transport) = try make([reply(payload)])
        #expect(try SSM4FactoryRead.sampleGroup(reads, using: client) == nil)
        #expect(transport.requests.count == 1)
    }

    @Test(arguments: [[UInt8(0x62)], [UInt8(0x62), 0x13, 0x21, 0x38],
                      [UInt8(0x62), 0x10, 0xB2, 0x47, 0x10, 0xB2, 0x48],
                      [UInt8(0x62), 0x10, 0xB2, 0x47, 0x99, 0x99, 0x00],
                      [UInt8(0x62), 0x13, 0x21, 0x38, 0x07, 0x10, 0xB2, 0x47, 0x00]])
    func malformedFactoryGroupFailsWithoutAnotherExchange(payload: [UInt8]) throws {
        let reads = [SSM4FactoryRead.chargingFixture(0x1321), .chargingFixture(0x10B2)]
        let (client, transport) = try make([reply(payload)])
        #expect(throws: DiagnosticTransportError.self) { try SSM4FactoryRead.sampleGroup(reads, using: client) }
        #expect(transport.requests.count == 1)
    }

    @Test func factoryGroupDoesNotRetryATimeoutOrAcceptDuplicateRequests() throws {
        let alternator = SSM4FactoryRead.chargingFixture(0x10B2)
        let battery = SSM4FactoryRead.chargingFixture(0x1321)
        let timeout = DiagnosticTransportError.timeout("synthetic")
        let (client, transport) = try make([.failure(timeout)])
        #expect(throws: DiagnosticTransportError.self) {
            try SSM4FactoryRead.sampleGroup([alternator, alternator], using: client)
        }
        #expect(transport.requests.isEmpty)
        #expect(throws: timeout) { try SSM4FactoryRead.sampleGroup([alternator, battery], using: client) }
        #expect(transport.requests.count == 1)
    }

    @Test func startupOpensTransportWithoutSendingProbesAndCloseIsExplicit() throws {
        let (client, transport) = try make([])
        #expect(transport.openCount == 1)
        #expect(transport.requests.isEmpty)
        #expect(client.version.contains("Synthetic packet adapter"))
        #expect(client.adapterVoltage() == 12.4)
        #expect(!client.allowsAutomaticProbing && client.stopPollingOnFirstFault)
        #expect(!client.batchingWorks && !client.aggressiveTiming)
        #expect(client.probePIDs([0x05, 0x0C]).isEmpty)
        client.relaxTiming()
        #expect(transport.requests.isEmpty)
        #expect(transport.closeCount == 0)
        client.close()
        #expect(transport.closeCount == 1)
    }

    @Test func supportPagingFollowsOnlyAdvertisedContinuationBits() throws {
        let (client, transport) = try make([
            reply([0x41, 0, 0x80, 0, 0, 1]),
            reply([0x41, 0x20, 0x80, 0, 0, 1]),
            reply([0x41, 0x40, 0x80, 0, 0, 0])
        ])
        #expect(try client.supportedPIDs() == [0x01, 0x20, 0x21, 0x40, 0x41])
        #expect(transport.requests.map(\.payload) == [[0x01, 0], [0x01, 0x20], [0x01, 0x40]])
        #expect(client.probePIDs([0x01, 0x05, 0x41]) == [0x01, 0x41])
        #expect(transport.requests.count == 3)
    }

    @Test func supportPagingReachesE0WithoutWrappingBackToZero() throws {
        var responses: [Result<DiagnosticReply, DiagnosticTransportError>] = []
        for base in stride(from: 0, through: 0xC0, by: 0x20) {
            responses.append(reply([0x41, UInt8(base), 0, 0, 0, 1]))
        }
        responses.append(reply([0x41, 0xE0, 0x80, 0, 0, 1]))
        let (client, transport) = try make(responses)
        let supported = try client.supportedPIDs()
        #expect(supported.contains(0xE1))
        #expect(!supported.contains(0))
        #expect(transport.requests.count == 8)
        #expect(transport.requests.last?.payload == [0x01, 0xE0])
    }

    @Test func laterSupportPageFaultDoesNotReturnPartialSuccessOrStartFallbackProbes() throws {
        let fault = DiagnosticTransportError.timeout("synthetic second page")
        let (client, transport) = try make([reply([0x41, 0, 0x80, 0, 0, 1]), .failure(fault)])
        #expect(throws: fault) { try client.supportedPIDs() }
        #expect(client.probePIDs([1]).isEmpty)
        #expect(transport.requests.count == 2)
    }

    @Test func singlePIDRequestsKeepTheirOwnReceiveTimesAndNeverReturnStaleValues() throws {
        let (client, transport) = try make([
            reply([0x41, 0x0C, 0x1A, 0xF8], time: 1_000),
            reply([0x41, 0x05, 0x7B], time: 1_001),
            reply([0x41, 0x05, 0x7C], time: 1_002)
        ])
        #expect(try client.readPIDs([0x0C, 0x05, 0x0C]) == [0x0C: [0x1A, 0xF8], 0x05: [0x7B]])
        #expect(client.lastMeasurementTimes == [0x0C: Date(timeIntervalSince1970: 1_000),
                                                0x05: Date(timeIntervalSince1970: 1_001)])
        #expect(try client.readPIDs([0x05]) == [0x05: [0x7C]])
        #expect(client.lastMeasurementTimes == [0x05: Date(timeIntervalSince1970: 1_002)])
        #expect(transport.requests.map(\.payload) == [[1, 0x0C], [1, 0x05], [1, 0x05]])
        #expect(transport.requests.allSatisfy { $0.endpoint == .engine })
    }

    @Test func truncatedPIDAndWrongPIDFailInsteadOfProducingAMeasurement() throws {
        let malformed: [[UInt8]] = [[0x41, 0x0C, 0x1A], [0x41, 0x05, 0x1A, 0xF8]]
        for bytes in malformed {
            let (client, _) = try make([reply(bytes)])
            #expect(throws: DiagnosticTransportError.self) { try client.readPIDs([0x0C]) }
            #expect(client.lastMeasurementTimes.isEmpty)
        }
    }

    private func signalled(_ semaphore: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: semaphore.wait(timeout: .now() + 2) == .success)
            }
        }
    }

    @Test func mixedSelectionSkipsRefusedChannelAndContinuesOtherReads() async throws {
        let (client, transport) = try make([reply([0x7F, 0x01, 0x31]), reply([0x41, 7, 128])])
        let session = OBDSession(client: client)
        defer { session.close() }
        let defs = OBDParameters.allParameters.filter { ["OBD06", "OBD07"].contains($0.id) }
        let items = defs.map { PollItem(parameter: $0, conversion: $0.conversions[0]) }
        let all = Dictionary(uniqueKeysWithValues: defs.map { ($0.id, $0) })
        let observed = DispatchSemaphore(value: 0)
        let rejected = DispatchSemaphore(value: 0)
        session.startPolling(items: items, allParameters: all, tolerateUnsupportedSelection: true,
                             onUnavailable: { ids in
                                 #expect(ids == ["OBD06"])
                                 rejected.signal()
                             }, onSample: { sample in
                                 #expect(Set(sample.values.keys) == ["OBD07"])
                                 session.stopPolling()
                                 observed.signal()
                             }, onError: { _, _ in Issue.record("Unrelated gauge stopped after a supported negative reply") })
        #expect(await signalled(observed))
        #expect(await signalled(rejected))
        // Reapplying a layout in the same session must not reprobe a refused PID.
        session.startPolling(items: items.filter { $0.parameter.id == "OBD06" }, allParameters: all,
                             tolerateUnsupportedSelection: true, onUnavailable: { _ in rejected.signal() },
                             onSample: { _ in Issue.record("A refused channel produced a value") },
                             onError: { _, _ in Issue.record("A refused channel was retried") })
        #expect(await signalled(rejected))
        _ = try await session.run { _ in () }
        #expect(transport.requests.map(\.payload) == [[1, 6], [1, 7]])
    }

    @Test func mixedSelectionStillStopsOnTransportFault() async throws {
        let (client, transport) = try make([.failure(.timeout("fixture"))])
        let session = OBDSession(client: client)
        defer { session.close() }
        let rpm = try #require(OBDParameters.allParameters.first { $0.id == "OBD0C" })
        let failed = DispatchSemaphore(value: 0)
        session.startPolling(items: [.init(parameter: rpm, conversion: rpm.conversions[0])], allParameters: [rpm.id: rpm],
                             tolerateUnsupportedSelection: true, onUnavailable: { _ in Issue.record("Timeout treated as unsupported") },
                             onSample: { _ in Issue.record("Timeout produced a value") },
                             onError: { _, fatal in
                                 #expect(fatal)
                                 failed.signal()
                             })
        #expect(await signalled(failed))
        _ = try await session.run { _ in () }
        #expect(transport.requests.count == 1)
    }

    @Test func preSendBacklogPausesAcrossLayoutRefreshUntilManualResume() async throws {
        let (client, transport) = try make([.failure(.preSendBacklog), reply([0x41, 0x0C, 0x10, 0x00])])
        let session = OBDSession(client: client)
        defer { session.close() }
        let rpm = try #require(OBDParameters.allParameters.first { $0.id == "OBD0C" })
        let paused = DispatchSemaphore(value: 0)
        let observed = DispatchSemaphore(value: 0)
        func apply(resume: Bool = false) {
            session.startPolling(items: [.init(parameter: rpm, conversion: rpm.conversions[0])], allParameters: [rpm.id: rpm],
                                 resumeAfterBacklog: resume, onSample: { _ in
                                     session.stopPolling()
                                     observed.signal()
                                 }, onError: { error, fatal in
                                     #expect(error as? DiagnosticTransportError == .preSendBacklog)
                                     #expect(!fatal)
                                     paused.signal()
                                 })
        }
        apply()
        #expect(await signalled(paused))
        apply()
        #expect(await signalled(paused))
        #expect(transport.requests.count == 1)
        #expect(client.requestCount == 0)
        apply(resume: true)
        #expect(await signalled(observed))
        _ = try await session.run { _ in () }
        #expect(transport.requests.count == 2)
        #expect(client.requestCount == 1)
    }

    @Test func completeVINPayloadLargerThanOneCANFrameIsValidatedAndNotLogged() throws {
        let syntheticVIN = "123456789ABCDEFGH"
        let (client, transport) = try make([reply([0x49, 0x02, 0x01] + Array(syntheticVIN.utf8))])
        var console: [String] = []
        client.traffic = { _, text in console.append(text) }
        #expect(try client.readVIN() == syntheticVIN)
        #expect(transport.requests.map(\.payload) == [[0x09, 0x02]])
        #expect(!console.joined().contains(syntheticVIN))
        #expect(!console.joined().contains("31 32 33 34 35 36 37 38 39"))
    }

    @Test func partialVINWrongItemCountAndInvalidCharactersAreErrors() throws {
        let valid = Array("123456789ABCDEFGH".utf8)
        let malformed: [[UInt8]] = [
            [0x49, 0x02, 1] + Array(valid.dropLast()),
            [0x49, 0x02, 1] + valid + [0],
            [0x49, 0x02, 2] + valid,
            [0x49, 0x02, 1] + Array("123456789ABCDEFGI".utf8),
            [0x49, 0x02, 1] + Array(valid.dropLast()) + [0xFF]
        ]
        for bytes in malformed {
            let (client, _) = try make([reply(bytes)])
            #expect(throws: DiagnosticTransportError.self) { try client.readVIN() }
        }
    }

    @Test func onlyDocumentedUnsupportedNegativesBecomeAbsentOptionalVIN() throws {
        let unsupported: [UInt8] = [0x11, 0x12, 0x31]
        for code in unsupported {
            let (client, _) = try make([reply([0x7F, 0x09, code])])
            #expect(try client.readVIN() == nil)
        }
        let rejected = DiagnosticTransportError.negativeResponse(service: 0x09, code: 0x22)
        let (client, _) = try make([reply([0x7F, 0x09, 0x22])])
        #expect(throws: rejected) { try client.readVIN() }
        let fault = DiagnosticTransportError.driver(operation: "read", code: 99, detail: "synthetic driver crash")
        let (broken, transport) = try make([.failure(fault)])
        #expect(throws: fault) { try broken.readVIN() }
        #expect(transport.requests.count == 1)
    }

    @Test func DTCCountIsHonoredAndOnlyZeroTrailingPaddingIsAccepted() throws {
        let (client, transport) = try make([
            reply([0x43, 2, 0x01, 0x33, 0x04, 0x20, 0, 0]),
            reply([0x47, 0]),
            reply([0x4A, 1, 0xC1, 0x23])
        ])
        let codes = try client.readTroubleCodes()
        #expect(codes.confirmed == ["P0133", "P0420"])
        #expect(codes.pending.isEmpty)
        #expect(codes.permanent == ["U0123"])
        #expect(transport.requests.map(\.payload) == [[3], [7], [0x0A]])
    }

    @Test func missingCountTruncatedDTCsAndUndeclaredCodesAreMalformed() throws {
        let malformed: [[UInt8]] = [[0x43], [0x43, 1, 0x01], [0x43, 2, 0x01, 0x33],
                                    [0x43, 0, 0x01, 0x33], [0x43, 1, 0, 0]]
        for bytes in malformed {
            let (client, transport) = try make([reply(bytes)])
            #expect(throws: DiagnosticTransportError.self) { try client.readTroubleCodes() }
            #expect(transport.requests.count == 1)
        }
    }

    @Test func optionalDTCSupportErrorsAreEmptyButTransportFaultsStopImmediately() throws {
        let (client, _) = try make([reply([0x43, 0]), reply([0x7F, 7, 0x11]), reply([0x7F, 0x0A, 0x31])])
        let codes = try client.readTroubleCodes()
        #expect(codes.confirmed.isEmpty && codes.pending.isEmpty && codes.permanent.isEmpty)
        let fault = DiagnosticTransportError.timeout("synthetic pending codes")
        let (broken, transport) = try make([reply([0x43, 0]), .failure(fault)])
        #expect(throws: fault) { try broken.readTroubleCodes() }
        #expect(transport.requests.map(\.payload) == [[3], [7]])
    }

    @Test func clearIsAnExplicitServiceAndRequiresItsExactAcknowledgement() throws {
        let (client, transport) = try make([reply([0x44])])
        #expect(transport.requests.isEmpty)
        try client.clearTroubleCodes()
        #expect(transport.requests.map(\.payload) == [[4]])
        let (wrong, _) = try make([reply([0x43, 0])])
        #expect(throws: DiagnosticTransportError.self) { try wrong.clearTroubleCodes() }
    }

    @Test func DIDReadsUseExplicitModuleRoutesAndRetainCompleteMultiSignalData() throws {
        let (client, transport) = try make([
            reply([0x62, 0x10, 0x22, 150, 151, 152, 153], address: 0x75B),
            reply([0x62, 0x10, 0x28, 0, 0, 1, 0x12, 0x34, 0x56,
                   0xAB, 0xCD, 0xEF, 0xFF, 0xFF, 0xFF], address: 0x75B)
        ])
        let values = try client.readDIDs(header: "753", response: "75B", dids: [0x1022, 0x1028])
        #expect(values[0x1022] == [150, 151, 152, 153])
        #expect(values[0x1028]?.count == 12)
        #expect(transport.requests.map(\.payload) == [[0x22, 0x10, 0x22], [0x22, 0x10, 0x28]])
        #expect(transport.requests.allSatisfy {
            $0.endpoint == DiagnosticEndpoint(requestID: 0x753, responseID: 0x75B)
        })
    }

    @Test func wrongDIDWrongECUAndUnexpectedNegativeResponsesFail() throws {
        let wrong: [Result<DiagnosticReply, DiagnosticTransportError>] = [
            reply([0x62, 0x10, 0x23, 1], address: 0x75B),
            reply([0x62, 0x10, 0x22, 1], address: 0x7AA),
            reply([0x7F, 0x22, 0x22], address: 0x75B),
            reply([0x7F, 0x01, 0x31], address: 0x75B)
        ]
        for response in wrong {
            let (client, transport) = try make([response])
            #expect(throws: DiagnosticTransportError.self) {
                try client.readDIDs(header: "753", response: "75B", dids: [0x1022])
            }
            #expect(transport.requests.count == 1)
        }
        let (client, transport) = try make([])
        #expect(throws: DiagnosticTransportError.self) {
            try client.readDIDs(header: "7G2", response: "75B", dids: [0x1022])
        }
        #expect(transport.requests.isEmpty)
    }

    @Test func DIDSurveyAsksOnlySuppliedIdentifiersWithoutWalkingSupportBitmaps() throws {
        let (client, transport) = try make([
            reply([0x7F, 0x22, 0x31], address: 0x7AA),
            reply([0x62, 0x10, 0xC0, 10], address: 0x7AA)
        ])
        let survey = try client.probeDIDs(header: "7A2", response: "7AA",
                                         dids: [0x10B4, 0x10C0, 0x10B4], giveUpAfter: 8)
        #expect(survey.answered == [0x10C0: [10]])
        #expect(survey.listed == nil)
        #expect(transport.requests.map(\.payload) == [[0x22, 0x10, 0xB4], [0x22, 0x10, 0xC0]])
    }

    @Test func DIDSurveyPropagatesFirstTimeoutWithoutRetryOrSilentOmission() throws {
        let fault = DiagnosticTransportError.timeout("synthetic DID")
        let (client, transport) = try make([.failure(fault)])
        #expect(throws: fault) {
            try client.probeDIDs(header: "7A2", response: "7AA", dids: [0x10B4, 0x10C0], giveUpAfter: 8)
        }
        #expect(transport.requests.count == 1)
    }

    @Test func genericRequestHasNoELMServiceOrPacketSizeRestriction() throws {
        let route = DiagnosticEndpoint(requestID: 0x7B0, responseID: 0x7B8)
        let payload: [UInt8] = [0xB0] + Array(repeating: 0xAA, count: 128)
        let expected = DiagnosticReply(responseID: 0x7B8, payload: [0xF0, 1, 2],
                                       adapterTimestampMicroseconds: 12345)
        let (client, transport) = try make([.success(expected)])
        #expect(try client.request(payload, endpoint: route, timeout: 9) == expected)
        #expect(transport.requests.first?.payload == payload)
        #expect(transport.requests.first?.endpoint == route)
        #expect(transport.requests.first?.timeout == 9)
    }

    @Test func freezeFrameRequesterReturnsFullValidatedReplyAndPreservesFaults() throws {
        let (client, _) = try make([reply([0x42, 0x02, 0, 0x04, 0x20]), reply([0x7F, 2, 0x31])])
        #expect(try client.answers(toOBD: [2, 2, 0]) == [[0x42, 0x02, 0, 0x04, 0x20]])
        #expect(try client.answers(toOBD: [2, 0, 0]).isEmpty)
        let (wrongFrame, _) = try make([reply([0x42, 0x02, 1, 0x04, 0x20])])
        #expect(throws: DiagnosticTransportError.self) { try wrongFrame.answers(toOBD: [2, 2, 0]) }
        let fault = DiagnosticTransportError.disconnected
        let (broken, _) = try make([.failure(fault)])
        #expect(throws: fault) { try broken.answers(toOBD: [2, 2, 0]) }
    }

    @Test func pacingUsesActualRequestStartsWithoutCatchUpAfterASlowReply() throws {
        let (client, transport) = try make([reply([0x41, 5, 80]), reply([0x41, 5, 81]), reply([0x41, 5, 82])], interval: 0.02)
        transport.beforeReply = { requestNumber in
            if requestNumber == 1 { Thread.sleep(forTimeInterval: 0.06) }
        }
        _ = try client.readPIDs([5])
        _ = try client.readPIDs([5])
        _ = try client.readPIDs([5])
        let times = transport.requests.map(\.monotonicTime)
        #expect(times[1] - times[0] >= 0.055)
        #expect(times[2] - times[1] >= 0.018)
    }

    @Test func slowTrafficObserverDoesNotConsumeTheNextPacketsPacingInterval() throws {
        let (client, transport) = try make([reply([0x41, 5, 80]), reply([0x41, 5, 81])], interval: 0.02)
        var delayed = false
        client.traffic = { direction, _ in
            if case .sent = direction, !delayed {
                delayed = true
                Thread.sleep(forTimeInterval: 0.06)
            }
        }
        _ = try client.readPIDs([5])
        _ = try client.readPIDs([5])
        #expect(transport.requests[1].monotonicTime - transport.requests[0].monotonicTime >= 0.018)
    }

    @Test func mixedTransportPacesFromReplyEvenWhenFirstHandoffIsDelayed() throws {
        let packets = [reply([0x41, 5, 100]), reply([0x41, 7, 128])]
        let transport = RecordingDiagnosticTransport(responses: packets)
        let interval = 0.03
        let client = DiagnosticOBDClient(transport: transport, minimumRequestInterval: interval,
                                         paceFromCompletion: true)
        try client.start()
        var firstWrite = 0.0
        transport.beforeReply = { count in
            if count == 1 {
                // The first diagnostic packet waits behind a helper operation.
                Thread.sleep(forTimeInterval: interval * 2)
                firstWrite = ProcessInfo.processInfo.systemUptime
            }
        }
        _ = try client.readPIDs([5, 7])
        #expect(transport.requests.count == 2)
        #expect(transport.requests[1].monotonicTime - firstWrite >= interval)
    }
}

extension SSM4FactoryRead {
    static func chargingFixture(_ did: UInt16) -> SSM4FactoryRead {
        let payload = [UInt8(did >> 8), UInt8(truncatingIfNeeded: did)]
        let channelID: String
        let bytes: Int
        let unit: String
        let scaling: DiagnosticScaling
        switch did {
        case 0x1321: (channelID, bytes, unit, scaling) = ("724", 2, "V", .init(divisor: 1_000))
        case 0x1322: (channelID, bytes, unit, scaling) = ("725", 4, "A", .init(divisor: 1_000, offset: -2_000))
        case 0x10B2: (channelID, bytes, unit, scaling) = ("294", 1, "%", .init())
        default: preconditionFailure("Unknown charging fixture")
        }
        return .init(endpoint: .engine, definition: .init(
            id: "ssm4.na.forester17my.12002.\(channelID)", name: "Charging fixture \(channelID)",
            protocolName: "subaru-fhican-on-isotp", requestAddress: 0x7E0, responseAddress: 0x7E8,
            request: [0x22] + payload, responsePrefix: [0x62] + payload,
            signals: [.init(id: channelID, name: "Reading", bitWidth: bytes * 8, scaling: scaling, unit: unit)],
            exactDataLength: bytes, provenance: [.init(sourceURL: "fixture://synthetic", license: "test", attribution: "test")],
            applicability: .init(models: ["Forester"], modelYears: [2017], ecuIdentifiers: ["12002"], markets: ["NA"])))
    }
}

private final class RecordingDiagnosticTransport: DiagnosticTransport, @unchecked Sendable {
    struct Request {
        let payload: [UInt8]
        let endpoint: DiagnosticEndpoint
        let timeout: TimeInterval
        let monotonicTime: TimeInterval
    }
    private(set) var isOpen = false
    private(set) var openCount = 0
    private(set) var closeCount = 0
    private(set) var requests: [Request] = []
    var beforeReply: ((Int) -> Void)?
    private var responses: [Result<DiagnosticReply, DiagnosticTransportError>]

    init(responses: [Result<DiagnosticReply, DiagnosticTransportError>]) { self.responses = responses }

    func open() throws -> DiagnosticAdapterInfo {
        isOpen = true
        openCount += 1
        return DiagnosticAdapterInfo(name: "Synthetic packet adapter", version: "fixture", voltage: 12.4)
    }

    func exchange(_ payload: [UInt8], endpoint: DiagnosticEndpoint, timeout: TimeInterval) throws -> DiagnosticReply {
        guard isOpen else { throw DiagnosticTransportError.disconnected }
        requests.append(Request(payload: payload, endpoint: endpoint, timeout: timeout,
                                monotonicTime: ProcessInfo.processInfo.systemUptime))
        beforeReply?(requests.count)
        guard !responses.isEmpty else { throw DiagnosticTransportError.malformed("Test has no queued response.") }
        return try responses.removeFirst().get()
    }

    func close() { isOpen = false; closeCount += 1 }
}
