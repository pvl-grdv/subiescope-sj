import Foundation
import Testing
@testable import SSMKit

@Suite("Native freeze-frame fault propagation")
struct NativeFreezeFrameTests {
    @Test(arguments: [UInt8(0x00), UInt8(0x0C)])
    func aClosedTransportFaultStopsAtTheFirstFailingRequest(_ failingPID: UInt8) throws {
        let transport = FrameFaultTransport(failingPID: failingPID)
        let client = DiagnosticOBDClient(transport: transport, minimumRequestInterval: 0)
        _ = try client.start()
        #expect(throws: DiagnosticTransportError.timeout("synthetic freeze frame")) {
            _ = try FreezeFrame.read(from: client)
        }
        #expect(!transport.isOpen)
        #expect(transport.requests == (failingPID == 0x00
            ? [[0x02, 0x02, 0x00], [0x02, 0x00, 0x00]]
            : [[0x02, 0x02, 0x00], [0x02, 0x00, 0x00], [0x02, 0x0C, 0x00]]))
    }

    @Test func anUnsupportedOptionalValueDoesNotDisconnectAHealthyTransport() throws {
        let transport = FrameFaultTransport(failingPID: 0x0C, closesOnFailure: false)
        let client = DiagnosticOBDClient(transport: transport, minimumRequestInterval: 0)
        _ = try client.start()
        let frame = try #require(try FreezeFrame.read(from: client))
        #expect(frame.code == "P0420")
        #expect(frame.readings.isEmpty)
        #expect(transport.isOpen)
        #expect(transport.requests.count == 3)
    }
}

private final class FrameFaultTransport: DiagnosticTransport, @unchecked Sendable {
    private(set) var isOpen = false
    private(set) var requests: [[UInt8]] = []
    let failingPID: UInt8
    let closesOnFailure: Bool

    init(failingPID: UInt8, closesOnFailure: Bool = true) {
        self.failingPID = failingPID
        self.closesOnFailure = closesOnFailure
    }

    func open() throws -> DiagnosticAdapterInfo {
        isOpen = true
        return DiagnosticAdapterInfo(name: "Synthetic frame transport", version: "1")
    }

    func close() { isOpen = false }

    func exchange(_ payload: [UInt8], endpoint: DiagnosticEndpoint, timeout: TimeInterval) throws -> DiagnosticReply {
        requests.append(payload)
        if payload == [0x02, failingPID, 0x00] {
            if closesOnFailure {
                isOpen = false
                throw DiagnosticTransportError.timeout("synthetic freeze frame")
            }
            return DiagnosticReply(responseID: endpoint.responseID, payload: [0x7F, 0x02, 0x31])
        }
        switch payload {
        case [0x02, 0x02, 0x00]:
            return DiagnosticReply(responseID: endpoint.responseID, payload: [0x42, 0x02, 0x00, 0x04, 0x20])
        case [0x02, 0x00, 0x00]:
            // Only PID 0C: failing it is also the final value, with no later
            // request available to expose a swallowed first transport failure.
            return DiagnosticReply(responseID: endpoint.responseID, payload: [0x42, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00])
        default:
            throw DiagnosticTransportError.invalidRequest("Unexpected synthetic frame request")
        }
    }
}
