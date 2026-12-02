import Foundation
import Testing
@testable import SSMKit

@Suite("CAN arithmetic against the pinned public opendbc decoder")
struct CANReferenceTests {
    private struct Fixture: Decodable {
        var upstreamRevision: String
        var vectors: [Vector]
    }
    private struct Vector: Decodable {
        var messageID: UInt32
        var payload: [UInt8]
        var signals: [Expected]
    }
    private struct Expected: Decodable {
        var name: String
        var rawBits: UInt64
        var rawValue: Double
        var value: Double
    }

    @Test func everyFieldMatchesIndependentReferenceAcrossSixPatterns() throws {
        // Generated from original opendbc code, not this Swift decoder/encoder.
        // All bytes are synthetic; these are not valid messages to send to a car.
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/CAN/opendbc-reference.json")
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        #expect(fixture.upstreamRevision == "341fb3d99334f1245018d89ca6aae981f07a63ae")
        #expect(fixture.vectors.count == 168)
        let decoder = try CANDecoder(profile: CANProfile.upstreamForesterSJ())
        var comparisons = 0
        for vector in fixture.vectors {
            let result = decoder.decode(CANFrame(interface: "synthetic", messageID: vector.messageID,
                                                  payload: vector.payload))
            guard case .decoded(_, let values) = result else {
                Issue.record("Expected a source-defined message: \(vector.messageID)")
                continue
            }
            #expect(values.count == vector.signals.count)
            for expected in vector.signals {
                let actual = try #require(values.first { $0.definition.name == expected.name })
                #expect(actual.rawBits == expected.rawBits)
                #expect(actual.rawValue == expected.rawValue)
                let tolerance = 1e-10 * max(1, abs(expected.value))
                #expect(abs(actual.value - expected.value) <= tolerance)
                comparisons += 1
            }
        }
        #expect(comparisons == 870)
    }
}
