import Foundation
import Testing
@testable import SSMKit

@Suite struct SSM4IdentificationTests {
    @Test func sharedTablesAndConflictingTablesStayDistinct() throws {
        let route = DiagnosticEndpoint.engine
        let match = SSM4IdentityPattern(mask: [0xFF, 0xF0, 0], value: [0x12, 0x30, 0])
        let target = SSM4IdentificationTarget(endpoint: route, candidates: [
            .init(index: 0, parameters: "one", codes: "codes", patterns: [match]),
            .init(index: 1, parameters: "two", codes: "codes", patterns: [])
        ])
        #expect(target.select(ssmID: [0x12, 0x34, 0x56]) == nil)
        #expect(target.select(ssmID: [0x99, 0x34, 0x56])?.candidates == [1])
        #expect(target.select(ssmID: [0x12, 0x34]) == nil)
        let shared = SSM4IdentificationTarget(endpoint: route, candidates: [
            .init(index: 0, parameters: "one", codes: "codes", patterns: [match]),
            .init(index: 1, parameters: "one", codes: "codes", patterns: [])
        ])
        #expect(shared.select(ssmID: [0x12, 0x34, 0x56])?.candidates == [0, 1])
    }

    @Test func identificationRequiresCorrectRouteEchoAndLength() throws {
        let target = SSM4IdentificationTarget(endpoint: .engine, candidates: [])
        guard case .noReply = try target.identify(reply: nil) else {
            Issue.record("Missing reply must stay distinct from an ECU rejection")
            return
        }
        guard case .rejected(0x31) = try target.identify(
            reply: .init(responseID: 0x7E8, payload: [0x7F, 0x22, 0x31])) else {
            Issue.record("The ECU response code should be preserved")
            return
        }
        for reply in [
            DiagnosticReply(responseID: 0x7E9, payload: [0x62, 0xF1, 0, 1, 2, 3]),
            DiagnosticReply(responseID: 0x7E8, payload: [0x62, 0xF1, 0x82, 1, 2, 3]),
            DiagnosticReply(responseID: 0x7E8, payload: [0x62, 0xF1, 0, 1, 2, 3, 0])
        ] {
            #expect(throws: DiagnosticTransportError.self) { try target.identify(reply: reply) }
        }
    }
}
