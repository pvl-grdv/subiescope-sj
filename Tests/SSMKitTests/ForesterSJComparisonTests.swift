import Foundation
import Testing
@testable import SSMKit

@Suite("Forester SJ read-only CAN comparisons")
struct ForesterSJComparisonTests {
    @Test func brakeSetChecksTheExactFamilyAndDecodesSignedPressure() throws {
        let catalog = try fixture()
        let set = try #require(catalog.foresterSJComparisons.first)
        #expect(set.kind == .brakes)
        #expect(set.reads.map(\.definition.request) == [[0x22, 0x10, 0x64], [0x22, 0x10, 0x2B],
                                                        [0x22, 0x10, 0x32], [0x22, 0x10, 0x33]])
        let wrong = try set.target.identify(reply: .init(responseID: 0x7B8, payload: [0x62, 0xF1, 0, 0xAB, 0, 0]))
        #expect(set.identifiedECU(from: wrong) == nil)
        #expect(set.identifiedECU(from: .noReply) == nil)
        let matched = try set.target.identify(reply: .init(responseID: 0x7B8, payload: [0x62, 0xF1, 0, 0xDE, 0, 0]))
        #expect(set.identifiedECU(from: matched) == [0xDE, 0, 0])

        let lamp = try set.reads[0].decode(.init(responseID: 0x7B8, payload: [0x62, 0x10, 0x64, 0xFF]))
        #expect(lamp.enumerationLabel == "On")
        let pressure = try set.reads[1].decode(.init(responseID: 0x7B8, payload: [0x62, 0x10, 0x2B, 0xFF, 0xFE]))
        #expect(pressure.rawValue == -2)
        #expect(pressure.value == -2.612)
        #expect(pressure.unit == "bar")
        #expect(throws: DiagnosticTransportError.self) {
            try set.reads[1].decode(.init(responseID: 0x7E8, payload: [0x62, 0x10, 0x2B, 0xFF, 0xFE]))
        }
        #expect(throws: DiagnosticDefinitionError.self) {
            try set.reads[1].decode(.init(responseID: 0x7B8, payload: [0x62, 0x10, 0x2B, 0xFF]))
        }
    }

    @Test func alteredIncompleteOrWrongRouteBrakeDefinitionsDoNotEnableComparisons() throws {
        #expect(try fixture(pressureDivisor: 1).foresterSJComparisons.isEmpty)
        #expect(try fixture(withoutSwitch: true).foresterSJComparisons.isEmpty)
        #expect(try fixture(replyID: 0x7B9).foresterSJComparisons.isEmpty)
        #expect(try fixture(profile: "another vehicle").foresterSJComparisons.isEmpty)
    }

    @Test func regionalXMLResolvesTheThreeExactReadPlans() throws {
        guard let source = ProcessInfo.processInfo.environment["SSM4_TEST_SOURCE"] else { return }
        let installation = try SSM4Installation(sourceURL: URL(fileURLWithPath: source))
        let catalog = try installation.catalog(for: #require(installation.preferredProfile).id)
        let sets = catalog.foresterSJComparisons
        #expect(sets.map(\.kind) == [.charging, .cvt, .brakes])
        #expect(sets.map { $0.target.endpoint.requestID } == [0x7E0, 0x7E1, 0x7B0])
        #expect(sets.map { $0.reads.count } == [4, 1, 4])
        #expect(sets[0].reads.last?.definition.request == [0x22, 0x11, 0x37])
        let atf = try sets[1].reads[0].decode(.init(responseID: 0x7E9, payload: [0x62, 0x10, 0xD2, 0x3D]))
        #expect(atf.value == 11)
        #expect(atf.unit == "°C")
    }

    private func fixture(profile: String = "NA-Forester-17MY", replyID: UInt32 = 0x7B8,
                         pressureDivisor: Int = 500, withoutSwitch: Bool = false) throws -> SSM4ReferenceCatalog {
        func row(_ channel: String, _ did: String, multiplier: Int, divisor: Int, isSwitch: Bool = false) -> [String: Any] {
            let patterns: [[String: Any]] = isSwitch ? [
                ["label": "Off", "attributes": ["Value": "$00"]],
                ["label": "On", "attributes": ["Value": "$FF"]],
            ] : []
            return ["channel_id": channel, "pid": did, "label": "Synthetic brake parameter", "unit": isSwitch ? "" : "bar",
                    "attributes": ["ByteLength": isSwitch ? "1" : "2", "BytePos": "1", "BitPos": "7",
                                   "BitSize": isSwitch ? "8" : "16", "ConvMethod": isSwitch ? "1" : "2",
                                   "Endian": "0", "Sign": isSwitch ? "0" : "1", "Significant": isSwitch ? "0" : "1",
                                   "LsbMul": String(multiplier), "LsbDiv": String(divisor), "Offset": "0"],
                    "conditions": [], "patterns": patterns, "variableScaling": []]
        }
        var rows = [row("13", "$102B", multiplier: 6530, divisor: pressureDivisor),
                    row("20", "$1032", multiplier: 10, divisor: 2),
                    row("21", "$1033", multiplier: 10, divisor: 2)]
        if !withoutSwitch { rows.append(row("41", "$1064", multiplier: 1, divisor: 1, isSwitch: true)) }
        let json: [String: Any] = ["schema_version": 1, "profile": profile, "ecus": [
            ["id": "12052", "system": "Synthetic Brake Control", "dtm": rows, "dtc": [],
             "sourceTables": ["DataMonitorDb": "12052_DTM.xml"],
             "identityPatterns": [["mask": [255, 0, 0], "value": [0xDE, 0, 0]]],
             "route": ["componentID": "701", "parameterID": "101", "handler": "CMD_FhiCan.dll",
                       "requestID": 0x7B0, "responseID": replyID, "protocolID": 6, "bitRate": 500_000,
                       "connectFlags": 0, "transmitFlags": 0x40]]]]
        return try JSONDecoder().decode(SSM4ReferenceCatalog.self, from: JSONSerialization.data(withJSONObject: json))
    }
}
