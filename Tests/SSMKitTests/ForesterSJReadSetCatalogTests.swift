import Foundation
import Testing
@testable import SSMKit

@Suite("Forester SJ capture read-set catalog")
struct ForesterSJReadSetCatalogTests {
    @Test func matchesPhysicalRouteAndFactoryIdentityBeforeReading() throws {
        let catalog = try displayFixture()
        let set = try #require(catalog.foresterSJReadSets.first)
        #expect(set.id == "12450")
        #expect(set.family == "12450")
        #expect(set.target.endpoint == .init(requestID: 0x7D5, responseID: 0x7DD))
        #expect(set.reads.map(\.definition.request) == [[0x22, 0x10, 0x21], [0x22, 0x10, 0x23], [0x22, 0x10, 0xA6]])
        let expected = try set.target.identify(reply: .init(responseID: 0x7DD, payload: [0x62, 0xF1, 0, 0xC1, 0x04, 0x22]))
        let other = try set.target.identify(reply: .init(responseID: 0x7DD, payload: [0x62, 0xF1, 0, 0xC0, 0x04, 0x22]))
        #expect(set.identifiedECU(from: expected) == [0xC1, 0x04, 0x22])
        #expect(set.identifiedECU(from: other) == nil)
        #expect(set.identifiedECU(from: .noReply) == nil)

        let reply = DiagnosticReply(responseID: 0x7DD, payload: [0x62, 0x10, 0x21, 0xFF])
        let decoded = try set.reads[0].decode(reply)
        #expect(decoded.enumerationLabel == "On")
    }

    @Test func refusesWrongProfileRouteAndUnreviewedGeometry() throws {
        #expect(try displayFixture(profile: "other vehicle").foresterSJReadSets.isEmpty)
        #expect(try displayFixture(replyID: 0x7DA).foresterSJReadSets.isEmpty)
        #expect(try displayFixture(component: "1702").foresterSJReadSets.isEmpty)
        #expect(try displayFixture(byteLength: 2).foresterSJReadSets.isEmpty)
        #expect(try displayFixture(firstStatusCode: "$01").foresterSJReadSets.isEmpty)
        #expect(try displayFixture(duplicateRow: true).foresterSJReadSets.isEmpty)
    }

    @Test func meterAllowsFactoryAliasesWithTheSameTablesAndMatchingMask() throws {
        let endpoint = DiagnosticEndpoint(requestID: 0x783, responseID: 0x78B)
        let expected = SSM4IdentityPattern(mask: [255, 255, 255], value: [0xC2, 0, 2])
        let overlapping = SSM4IdentityPattern(mask: [255, 255, 0], value: [0xC2, 0, 0])

        func identify(aliasParameters: String, aliasPatterns: [SSM4IdentityPattern],
                      family: String = "12440") throws -> [UInt8]? {
            let target = SSM4IdentificationTarget(endpoint: endpoint, candidates: [
                .init(index: 0, parameters: "Meter_DTM.xml", codes: "Meter_DTC.xml", patterns: [expected]),
                .init(index: 1, parameters: aliasParameters, codes: "Meter_DTC.xml", patterns: aliasPatterns)
            ])
            let set = ForesterSJReadSet(family: family, title: "Synthetic meter", target: target, reads: [], ecuIndex: 0)
            let reply = DiagnosticReply(responseID: 0x78B, payload: [0x62, 0xF1, 0, 0xC2, 0, 2])
            return try set.identifiedECU(from: target.identify(reply: reply))
        }

        #expect(try identify(aliasParameters: "Meter_DTM.xml", aliasPatterns: [expected]) == [0xC2, 0, 2])
        #expect(try identify(aliasParameters: "Meter_DTM.xml", aliasPatterns: []) == [0xC2, 0, 2])
        #expect(try identify(aliasParameters: "Other_DTM.xml", aliasPatterns: [expected]) == nil)
        #expect(try identify(aliasParameters: "Meter_DTM.xml", aliasPatterns: [overlapping]) == nil)
        #expect(try identify(aliasParameters: "Meter_DTM.xml", aliasPatterns: [expected], family: "other") == nil)
    }

    @Test func regionalXMLResolvesAllFifteenBoundedPlans() throws {
        guard let source = ProcessInfo.processInfo.environment["SSM4_TEST_SOURCE"] else { return }
        let installation = try SSM4Installation(sourceURL: URL(fileURLWithPath: source))
        let profile = try #require(installation.preferredProfile)
        for language in SSM4Installation.LabelLanguage.allCases {
            let catalog = try installation.catalog(for: profile.id, language: language)
            let sets = catalog.foresterSJReadSets
            #expect(Set(sets.map(\.family)) == [
                "12002", "12022", "12052", "12071", "12081", "12091", "12201", "12401",
                "12418", "12425", "12440", "12450", "12530", "12531", "12536"
            ])
            for set in sets {
                #expect(!set.reads.isEmpty)
                #expect(Set(set.reads.map(\.definition.request)).count == set.reads.count)
                for read in set.reads {
                    #expect(read.endpoint == set.target.endpoint)
                    #expect(read.definition.request.count == 3)
                    #expect(read.definition.request.first == 0x22)
                    try read.definition.validate()
                }
            }
            let transmission = try #require(sets.first(where: { $0.family == "12022" }))
            let ratio = try #require(transmission.reads.first(where: { $0.definition.request == [0x22, 0x11, 0x3E] }))
            let value = try ratio.decode(.init(responseID: 0x7E9, payload: [0x62, 0x11, 0x3E, 0x02, 0x80]))
            #expect(value.value == 2.5)
            let occupant = try #require(sets.first(where: { $0.family == "12081" }))
            let seat = try #require(occupant.reads.first)
            let seatValue = try seat.decode(.init(responseID: 0x75E, payload: [0x62, 0x10, 0x21, 0xB1, 0x42]))
            #expect(seatValue.rawValue == 5)
        }
    }

    private func displayFixture(profile: String = "NA-Forester-17MY", replyID: UInt32 = 0x7DD,
                                component: String = "1701", byteLength: Int = 1, firstStatusCode: String = "$00",
                                duplicateRow: Bool = false) throws -> SSM4ReferenceCatalog {
        func row(_ channel: String, _ pid: String, _ label: String, _ values: [String]) -> [String: Any] {
            [
                "channel_id": channel, "pid": pid, "label": label, "unit": "",
                "attributes": [
                    "ByteLength": String(byteLength), "BytePos": "1", "BitPos": "7", "BitSize": "8",
                    "Endian": "0", "Sign": "0", "ConvMethod": "1", "LsbMul": "1",
                    "LsbDiv": "1", "Significant": "0", "Offset": "0", "DispFlag": "3", "SupportFlag": "3"
                ],
                "conditions": [], "patterns": values.map {
                    ["attributes": ["Value": $0], "label": $0 == "$FF" ? "On" : "Status " + $0]
                }, "variableScaling": []
            ]
        }
        var rows = [
            row("4", "$1021", "Synthetic hardware status", [firstStatusCode, "$FF"]),
            row("6", "$1023", "Synthetic CAN status", ["$00", "$FF"]),
            row("85", "$10A6", "Synthetic control", ["$00", "$F0", "$FA", "$FB", "$FC", "$FD", "$FE", "$FF"]),
        ]
        if duplicateRow { rows.append(rows[0]) }
        let json: [String: Any] = ["schema_version": 1, "profile": profile, "ecus": [
            ["id": "12450", "system": "Synthetic Display", "dtm": rows, "dtc": [],
             "sourceTables": ["DataMonitorDb": "12450_DTM.xml"],
             "identityPatterns": [["mask": [255, 255, 255], "value": [0xC1, 0x04, 0x22]]],
             "route": ["componentID": component, "parameterID": "101", "handler": "CMD_FhiCan.dll",
                       "requestID": 0x7D5, "responseID": replyID, "protocolID": 6, "bitRate": 500_000,
                       "connectFlags": 0, "transmitFlags": 0x40]]
        ]]
        return try JSONDecoder().decode(SSM4ReferenceCatalog.self, from: JSONSerialization.data(withJSONObject: json))
    }
}
