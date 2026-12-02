import Foundation
import Testing
@testable import SSMKit

struct DiagnosticTransportTests {
    @Test func addressAndIdentifierAreValidatedTogether() throws {
        let endpoint = DiagnosticEndpoint.engine
        let reply = DiagnosticReply(responseID: 0x7E8, payload: [0x62, 0x10, 0xD2, 90])
        #expect(try DiagnosticResponse.data(in: reply, endpoint: endpoint, requestService: 0x22,
                                            positivePrefix: [0x62, 0x10, 0xD2]) == [90])
        #expect(throws: DiagnosticTransportError.self) {
            try DiagnosticResponse.data(in: reply, endpoint: .init(requestID: 0x7A3, responseID: 0x7AB),
                                        requestService: 0x22, positivePrefix: [0x62, 0x10, 0xD2])
        }
        #expect(throws: DiagnosticTransportError.self) {
            try DiagnosticResponse.data(in: reply, endpoint: endpoint, requestService: 0x22,
                                        positivePrefix: [0x62, 0x10, 0xD3])
        }
    }

    @Test func negativeResponseIsNotAnEmptySuccessfulValue() {
        #expect(throws: DiagnosticTransportError.negativeResponse(service: 0x22, code: 0x31)) {
            try DiagnosticResponse.data(in: .init(responseID: 0x7E8, payload: [0x7F, 0x22, 0x31]),
                                        endpoint: .engine, requestService: 0x22, positivePrefix: [0x62])
        }
        #expect(throws: DiagnosticTransportError.self) {
            try DiagnosticResponse.data(in: .init(responseID: 0x7E8, payload: [0x7F, 0x19, 0x31]),
                                        endpoint: .engine, requestService: 0x22, positivePrefix: [0x62])
        }
    }

    @Test func endpointsSupportExplicit29BitAddresses() throws {
        try DiagnosticEndpoint(requestID: 0x18DA10F1, responseID: 0x18DAF110, extendedID: true).validate()
        #expect(throws: DiagnosticTransportError.self) {
            try DiagnosticEndpoint(requestID: 0x18DA10F1, responseID: 0x18DAF110).validate()
        }
        #expect(throws: DiagnosticTransportError.self) {
            try DiagnosticEndpoint(requestID: 0x7E0, responseID: 0x7E0).validate()
        }
    }

    @Test func validationDoesNotLimitServicesToOBDModes() throws {
        // The caller supplies the protocol's prefix; SSM replies need not be request + 0x40.
        let reply = DiagnosticReply(responseID: 0x7E8, payload: [0xEA, 1, 2, 3])
        #expect(try DiagnosticResponse.data(in: reply, endpoint: .engine, requestService: 0xAA,
                                            positivePrefix: [0xEA]) == [1, 2, 3])
    }
}
