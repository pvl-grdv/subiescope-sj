import Foundation
import Testing
@testable import SSMKit

@Suite("Read-only module services (synthetic packets)")
struct DiagnosticServicesTests {
    // Deliberately not request + 8: routing is always supplied by the caller.
    private let module = DiagnosticEndpoint(requestID: 0x701, responseID: 0x6A2)

    private func make(_ responses: [Result<DiagnosticReply, DiagnosticTransportError>],
                      interval: TimeInterval = 0) throws -> (DiagnosticOBDClient, ServiceFixtureTransport) {
        let transport = ServiceFixtureTransport(responses: responses)
        let client = DiagnosticOBDClient(transport: transport, minimumRequestInterval: interval)
        try client.start()
        return (client, transport)
    }

    private func reply(_ payload: [UInt8], address: UInt32 = 0x6A2) -> DiagnosticReply {
        DiagnosticReply(responseID: address, payload: payload,
                        receivedAt: Date(timeIntervalSince1970: 1234),
                        adapterTimestampMicroseconds: 0x1_2345_6789)
    }

    private func expectMalformed<T>(_ action: () throws -> T) {
        do {
            _ = try action()
            Issue.record("An invalid service response was accepted")
        } catch {
            guard let diagnostic = error as? DiagnosticTransportError,
                  case .malformed = diagnostic else {
                Issue.record("Expected a malformed response error, received \(error)")
                return
            }
        }
    }

    @Test func softwareInformationReadsTheExactIdentifierAndPreservesRawBytes() throws {
        let text = Array("DEMO-42".utf8)
        let expected = reply([0x62, 0xF1, 0x89] + text + [0, 0])
        let (client, transport) = try make([.success(expected)])
        let version = try DiagnosticServices(client: client).readSSM4SoftwareInformation(endpoint: module)
        #expect(version.reply == expected)
        #expect(version.text == "DEMO-42")
        #expect(transport.requests.map(\.payload) == [[0x22, 0xF1, 0x89]])
        #expect(transport.requests.first?.endpoint == module)
    }

    @Test func softwareInformationPreservesBinaryValuesAndDoesNotRetryRejections() throws {
        let expected = reply([0x62, 0xF1, 0x89, 0xDE, 0xAD, 0])
        let (client, _) = try make([.success(expected)])
        let version = try DiagnosticServices(client: client).readSSM4SoftwareInformation(endpoint: module)
        #expect(version.reply == expected)
        #expect(version.text == nil)

        let (rejecting, rejected) = try make([.success(reply([0x7F, 0x22, 0x31]))])
        #expect(throws: DiagnosticTransportError.negativeResponse(service: 0x22, code: 0x31)) {
            try DiagnosticServices(client: rejecting).readSSM4SoftwareInformation(endpoint: module)
        }
        #expect(rejected.requests.count == 1)
    }

    @Test func DIDUsesExplicitRouteBigEndianIdentifierAndCurrentClientTimeout() throws {
        let expected = reply([0x62, 0x01, 0x23, 0xAB, 0, 0xFF, 0])
        let (client, transport) = try make([.success(expected)])
        let services = DiagnosticServices(client: client)
        client.requestTimeout = 0.75
        #expect(try services.readDID(0x0123, endpoint: module) == expected)
        #expect(transport.requests.count == 1)
        #expect(transport.requests.first?.payload == [0x22, 0x01, 0x23])
        #expect(transport.requests.first?.endpoint == module)
        #expect(transport.requests.first?.timeout == 0.75)
        #expect(transport.openCount == 1 && transport.closeCount == 0)
    }

    @Test func DIDNeverTrimsUnqualifiedValuesOrTheirTrailingZeros() throws {
        let expected = reply([0x62, 0xFF, 0x00, 0, 0, 0, 0])
        let (client, _) = try make([.success(expected)])
        #expect(try DiagnosticServices(client: client).readDID(0xFF00, endpoint: module) == expected)
    }

    @Test func DIDRejectsWrongServiceWrongIdentifierAndMissingValue() throws {
        let malformed: [[UInt8]] = [
            [], [0x62], [0x62, 0x01], [0x62, 0x01, 0x23],
            [0x61, 0x01, 0x23, 1], [0x62, 0x01, 0x24, 1], [0x62, 0x23, 0x01, 1]
        ]
        for payload in malformed {
            let (client, transport) = try make([.success(reply(payload))])
            expectMalformed { try DiagnosticServices(client: client).readDID(0x0123, endpoint: module) }
            #expect(transport.requests.count == 1)
        }
    }

    @Test func BothServicesRejectReplyAddressInferredAsRequestPlusEight() throws {
        let (didClient, _) = try make([.success(reply([0x62, 0x01, 0x23, 1], address: 0x709))])
        expectMalformed { try DiagnosticServices(client: didClient).readDID(0x0123, endpoint: module) }
        let (dtcClient, _) = try make([.success(reply([0x59, 0x02, 0xFF], address: 0x709))])
        expectMalformed { try DiagnosticServices(client: dtcClient).readDTCs(endpoint: module) }
    }

    @Test func Explicit29BitModuleAddressesAreRetained() throws {
        let route = DiagnosticEndpoint(requestID: 0x18DA10F1, responseID: 0x18DAF122, extendedID: true)
        let expected = reply([0x62, 0x01, 0x23, 1], address: route.responseID)
        let transport = ServiceFixtureTransport(responses: [.success(expected)])
        let client = DiagnosticOBDClient(transport: transport, endpoint: route, minimumRequestInterval: 0)
        try client.start()
        #expect(try DiagnosticServices(client: client).readDID(0x0123, endpoint: route) == expected)
        #expect(transport.requests.first?.endpoint == route)
    }

    @Test func DTCKeepsThreeByteCodesRawStatusOrderDuplicatesAndMetadata() throws {
        let expected = reply([0x59, 0x02, 0xA5,
                              0xE1, 0x23, 0x45, 0xF3,
                              0x00, 0xC1, 0x23, 0x00,
                              0xE1, 0x23, 0x45, 0x41])
        let (client, transport) = try make([.success(expected)])
        let report = try DiagnosticServices(client: client).readDTCs(endpoint: module, statusMask: 0x24)
        #expect(report.reply == expected)
        #expect(report.statusAvailabilityMask == 0xA5)
        #expect(report.records == [.init(code: 0xE12345, status: 0xF3),
                                   .init(code: 0x00C123, status: 0),
                                   .init(code: 0xE12345, status: 0x41)])
        #expect(transport.requests.map(\.payload) == [[0x19, 0x02, 0x24]])
        #expect(transport.requests.first?.endpoint == module)
    }

    @Test func AvailabilityOnlyIsAValidEmptyDTCReport() throws {
        let expected = reply([0x59, 0x02, 0xFF])
        let (client, transport) = try make([.success(expected)])
        let report = try DiagnosticServices(client: client).readDTCs(endpoint: module)
        #expect(report.records.isEmpty)
        #expect(report.statusAvailabilityMask == 0xFF)
        #expect(report.reply == expected)
        #expect(transport.requests.map(\.payload) == [[0x19, 0x02, 0xFF]])
    }

    @Test func ZeroMaskAndZeroAvailabilityAreNotReplacedWithDefaults() throws {
        let (client, transport) = try make([.success(reply([0x59, 0x02, 0]))])
        let report = try DiagnosticServices(client: client).readDTCs(endpoint: module, statusMask: 0)
        #expect(report.statusAvailabilityMask == 0 && report.records.isEmpty)
        #expect(transport.requests.map(\.payload) == [[0x19, 0x02, 0]])
    }

    @Test func CompleteAllZeroDTCRecordIsPreservedWithoutAProfileThatDefinesPadding() throws {
        let expected = reply([0x59, 0x02, 0xFF, 0, 0, 0, 0])
        let (client, _) = try make([.success(expected)])
        let report = try DiagnosticServices(client: client).readDTCs(endpoint: module)
        #expect(report.records == [.init(code: 0, status: 0)])
        #expect(report.reply == expected)
    }

    @Test func DTCRejectsWrongSubfunctionMissingAvailabilityAndPartialRecords() throws {
        let malformed: [[UInt8]] = [
            [], [0x59], [0x59, 0x02], [0x58, 0x02, 0xFF], [0x59, 0x01, 0xFF],
            [0x59, 0x02, 0xFF, 0x12], [0x59, 0x02, 0xFF, 0x12, 0x34],
            [0x59, 0x02, 0xFF, 0x12, 0x34, 0x56],
            [0x59, 0x02, 0xFF, 0x12, 0x34, 0x56, 0x78, 0],
            [0x59, 0x02, 0xFF, 0, 0, 0], [0x59, 0x02, 0xFF, 0, 0]
        ]
        for payload in malformed {
            let (client, transport) = try make([.success(reply(payload))])
            expectMalformed { try DiagnosticServices(client: client).readDTCs(endpoint: module) }
            #expect(transport.requests.count == 1)
        }
    }

    @Test func UnsupportedAndOtherNRCsStayErrorsForBothServicesWithoutRetry() throws {
        let codes: [UInt8] = [0x11, 0x12, 0x22, 0x31, 0x33, 0x78]
        for code in codes {
            let (didClient, didTransport) = try make([.success(reply([0x7F, 0x22, code]))])
            #expect(throws: DiagnosticTransportError.negativeResponse(service: 0x22, code: code)) {
                try DiagnosticServices(client: didClient).readDID(0x0123, endpoint: module)
            }
            let (dtcClient, dtcTransport) = try make([.success(reply([0x7F, 0x19, code]))])
            #expect(throws: DiagnosticTransportError.negativeResponse(service: 0x19, code: code)) {
                try DiagnosticServices(client: dtcClient).readDTCs(endpoint: module)
            }
            #expect(didTransport.requests.count == 1 && dtcTransport.requests.count == 1)
            #expect(didTransport.closeCount == 0 && dtcTransport.closeCount == 0)
        }
    }

    @Test func MalformedOrUnrelatedNRCsAreNotMisreportedAsECURejections() throws {
        let malformedDID: [[UInt8]] = [[0x7F, 0x22], [0x7F, 0x19, 0x31], [0x7F, 0x22, 0x31, 0]]
        for payload in malformedDID {
            let (client, _) = try make([.success(reply(payload))])
            expectMalformed { try DiagnosticServices(client: client).readDID(0x0123, endpoint: module) }
        }
        let malformedDTC: [[UInt8]] = [[0x7F, 0x19], [0x7F, 0x22, 0x31], [0x7F, 0x19, 0x31, 0]]
        for payload in malformedDTC {
            let (client, _) = try make([.success(reply(payload))])
            expectMalformed { try DiagnosticServices(client: client).readDTCs(endpoint: module) }
        }
    }

    @Test func TransportFailurePropagatesWithoutExtraCommandsOrCleanup() throws {
        let fault = DiagnosticTransportError.timeout("synthetic module")
        let (didClient, didTransport) = try make([.failure(fault)])
        #expect(throws: fault) { try DiagnosticServices(client: didClient).readDID(0x0123, endpoint: module) }
        let (dtcClient, dtcTransport) = try make([.failure(fault)])
        #expect(throws: fault) { try DiagnosticServices(client: dtcClient).readDTCs(endpoint: module) }
        #expect(didTransport.requests.map(\.payload) == [[0x22, 0x01, 0x23]])
        #expect(dtcTransport.requests.map(\.payload) == [[0x19, 0x02, 0xFF]])
        #expect(didTransport.openCount == 1 && dtcTransport.openCount == 1)
        #expect(didTransport.closeCount == 0 && dtcTransport.closeCount == 0)
    }

    @Test func TypedServicesAndLiveOBDShareTheSamePacingBudgetAndTransport() throws {
        let secondModule = DiagnosticEndpoint(requestID: 0x702, responseID: 0x6F2)
        let (client, transport) = try make([
            .success(reply([0x41, 0x0C, 0x1A, 0xF8], address: 0x7E8)),
            .success(reply([0x62, 0x01, 0x23, 1])),
            .success(reply([0x59, 0x02, 0xFF], address: 0x6F2))
        ], interval: 0.02)
        let services = DiagnosticServices(client: client)
        _ = try client.readPID(0x0C)
        _ = try services.readDID(0x0123, endpoint: module)
        _ = try services.readDTCs(endpoint: secondModule)
        #expect(transport.requests.map(\.payload) == [[0x01, 0x0C], [0x22, 0x01, 0x23], [0x19, 0x02, 0xFF]])
        #expect(transport.requests.map(\.endpoint) == [.engine, module, secondModule])
        let times = transport.requests.map(\.time)
        #expect(times[1] - times[0] >= 0.018)
        #expect(times[2] - times[1] >= 0.018)
        #expect(transport.openCount == 1)
    }
}

/// The fake replaces only hardware I/O; the real client performs routing,
/// validation, serialization, and aggregate pacing for every service call.
private final class ServiceFixtureTransport: DiagnosticTransport, @unchecked Sendable {
    struct Request {
        let payload: [UInt8]
        let endpoint: DiagnosticEndpoint
        let timeout: TimeInterval
        let time: TimeInterval
    }
    private(set) var isOpen = false
    private(set) var openCount = 0
    private(set) var closeCount = 0
    private(set) var requests: [Request] = []
    private var responses: [Result<DiagnosticReply, DiagnosticTransportError>]

    init(responses: [Result<DiagnosticReply, DiagnosticTransportError>]) { self.responses = responses }

    func open() throws -> DiagnosticAdapterInfo {
        isOpen = true
        openCount += 1
        return DiagnosticAdapterInfo(name: "Synthetic module adapter", version: "fixture")
    }

    func exchange(_ payload: [UInt8], endpoint: DiagnosticEndpoint, timeout: TimeInterval) throws -> DiagnosticReply {
        guard isOpen else { throw DiagnosticTransportError.disconnected }
        requests.append(Request(payload: payload, endpoint: endpoint, timeout: timeout,
                                time: ProcessInfo.processInfo.systemUptime))
        guard !responses.isEmpty else { throw DiagnosticTransportError.malformed("Synthetic response queue exhausted") }
        return try responses.removeFirst().get()
    }

    func close() { isOpen = false; closeCount += 1 }
}
