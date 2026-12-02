import Foundation
import Testing
@testable import SSMKit

@Suite("Forester research candidates (offline)")
struct DiagnosticCandidateCatalogTests {
    private func entry(_ header: UInt32, _ did: UInt16) throws -> DiagnosticResearchCandidate {
        let catalog = try DiagnosticCandidateCatalog.bundledForester()
        return try #require(catalog.entries.first {
            $0.definition.requestAddress == header
                && $0.definition.request == [0x22, UInt8(did >> 8), UInt8(did & 0xFF)]
        })
    }

    @Test func bundledSelectionHasThreeGroupsAndNoVerifiedTargetClaims() throws {
        let catalog = try DiagnosticCandidateCatalog.bundledForester()
        #expect(catalog.entries.count == 24)
        #expect(catalog.entries.reduce(0) { $0 + $1.definition.signals.count } == 30)
        #expect(catalog.entries(in: .cvtAWD).count == 17)
        #expect(catalog.entries(in: .abs).count == 5)
        #expect(catalog.entries(in: .tpms).count == 2)
        #expect(catalog.reviewedModelYear == 2017)
        #expect(catalog.source.revision == "dc607d172e52c4d575463457e0ff19828b982e0a")
        #expect(catalog.source.license == "CC-BY-SA-4.0")
        for entry in catalog.entries {
            let definition = entry.definition
            #expect(definition.verification.status == .candidate)
            #expect(definition.applicability.modelYears.isEmpty)
            #expect(definition.applicability.ecuIdentifiers.isEmpty)
            #expect(definition.applicability.calibrationIdentifiers.isEmpty)
            #expect(definition.exactDataLength == nil)
            #expect(entry.sourceDebug == true || entry.sourceDebugFilter != nil)
            let endpoint = try definition.mode22ReadEndpoint()
            #expect(endpoint.requestID != endpoint.responseID)
        }
    }

    @Test func sensorIdentificationIsReadOnceOnly() throws {
        let identification = try entry(0x753, 0x1028)
        #expect(identification.usage == .identificationRead)
        #expect(!identification.allowsMonitoring)
        #expect(try entry(0x753, 0x1022).allowsMonitoring)
        let identifiers = try DiagnosticDefinitionDecoder.decode(
            response: [0x62, 0x10, 0x28, 0, 0, 1, 0x12, 0x34, 0x56,
                       0xAB, 0xCD, 0xEF, 0xFF, 0xFF, 0xFF],
            from: 0x75B, using: identification.definition)
        #expect(identifiers.map(\.rawValue) == [1, 1_193_046, 11_259_375, 16_777_215])
    }

    @Test func sourceAmbiguitiesRemainVisibleRatherThanGuessed() throws {
        for did in [UInt16(0x113A), 0x1141, 0x12B1] {
            #expect(try entry(0x7A3, did).definition.signals.first?.unit == "unknown")
        }
        let targetRatio = try entry(0x7A3, 0x113D).definition.signals[0]
        #expect(targetRatio.bitWidth == 8)
        #expect(targetRatio.scaling.multiplier == 256)
        #expect(targetRatio.scaling.divisor == 65535)
        let steering = try entry(0x7B0, 0x1029)
        #expect(steering.sourceDebugFilter?.years == [2017])
        #expect(steering.definition.applicability.modelYears.isEmpty)
    }

    // Adapted public OBDb fixtures, CC-BY-SA-4.0, at the pinned revision above.
    // Source/default.json and Source/Fixtures retain originals and their source manifest.
    // Changes: CAN header and ISO-TP length removed; expected values expressed in Swift.
    // Years are 2025 (CVT/AWD), 2015 (steering), and 2016 (tires), not target validation.
    @Test func publishedOtherYearFixturesDecodeThroughTheBundledDefinitions() throws {
        struct Fixture {
            let header: UInt32
            let did: UInt16
            let hex: String
            let expected: [String: Double?]
        }
        let fixtures: [Fixture] = [
            .init(header: 0x7A3, did: 0x10D2, hex: "6210D242", expected: ["FORESTER_CVT_T": 16]),
            .init(header: 0x7A3, did: 0x10D2, hex: "6210D293", expected: ["FORESTER_CVT_T": 97]),
            .init(header: 0x7A3, did: 0x12B5, hex: "6212B50000", expected: ["FORESTER_AWD_SOLENOID_ACTUAL_CURRENT": 0]),
            .init(header: 0x7A3, did: 0x12B5, hex: "6212B50122", expected: ["FORESTER_AWD_SOLENOID_ACTUAL_CURRENT": 290]),
            .init(header: 0x7A3, did: 0x12B5, hex: "6212B501B3", expected: ["FORESTER_AWD_SOLENOID_ACTUAL_CURRENT": 435]),
            .init(header: 0x7B0, did: 0x1029, hex: "6210290000", expected: ["FORESTER_STEER_ANGLE": 0]),
            .init(header: 0x7B0, did: 0x1029, hex: "621029000D", expected: ["FORESTER_STEER_ANGLE": 13]),
            .init(header: 0x7B0, did: 0x1029, hex: "6210290011", expected: ["FORESTER_STEER_ANGLE": 17]),
            .init(header: 0x7B0, did: 0x1029, hex: "6210290012", expected: ["FORESTER_STEER_ANGLE": 18]),
            .init(header: 0x7B0, did: 0x1029, hex: "6210290018", expected: ["FORESTER_STEER_ANGLE": 24]),
            .init(header: 0x7B0, did: 0x1029, hex: "621029004B", expected: ["FORESTER_STEER_ANGLE": 75]),
            .init(header: 0x7B0, did: 0x1029, hex: "62102900D4", expected: ["FORESTER_STEER_ANGLE": 212]),
            .init(header: 0x7B0, did: 0x1029, hex: "6210290112", expected: ["FORESTER_STEER_ANGLE": 274]),
            .init(header: 0x7B0, did: 0x1029, hex: "621029FFE6", expected: ["FORESTER_STEER_ANGLE": -26]),
            .init(header: 0x7B0, did: 0x1029, hex: "621029FFFC", expected: ["FORESTER_STEER_ANGLE": -4]),
            .init(header: 0x753, did: 0x1022, hex: "62102200000000", expected: ["FORESTER_TP_FL": nil, "FORESTER_TP_FR": nil, "FORESTER_TP_RR": nil, "FORESTER_TP_RL": nil]),
            .init(header: 0x753, did: 0x1022, hex: "62102200000092", expected: ["FORESTER_TP_RL": 29.2]),
            .init(header: 0x753, did: 0x1022, hex: "62102200009200", expected: ["FORESTER_TP_RR": 29.2]),
            .init(header: 0x753, did: 0x1022, hex: "621022D0D7D1D9", expected: ["FORESTER_TP_FL": 41.6, "FORESTER_TP_FR": 43, "FORESTER_TP_RR": 41.8, "FORESTER_TP_RL": 43.4]),
            .init(header: 0x753, did: 0x1022, hex: "621022D6D9D8CB", expected: ["FORESTER_TP_FL": 42.8, "FORESTER_TP_FR": 43.4, "FORESTER_TP_RR": 43.2, "FORESTER_TP_RL": 40.6]),
            .init(header: 0x753, did: 0x1022, hex: "621022D6DAD8CC", expected: ["FORESTER_TP_FL": 42.8, "FORESTER_TP_FR": 43.6, "FORESTER_TP_RR": 43.2, "FORESTER_TP_RL": 40.8]),
            .init(header: 0x753, did: 0x1022, hex: "621022D7DAD7CC", expected: ["FORESTER_TP_FL": 43, "FORESTER_TP_FR": 43.6, "FORESTER_TP_RR": 43, "FORESTER_TP_RL": 40.8]),
        ]
        for fixture in fixtures {
            let definition = try entry(fixture.header, fixture.did).definition
            let bytes = stride(from: 0, to: fixture.hex.count, by: 2).map { offset in
                let start = fixture.hex.index(fixture.hex.startIndex, offsetBy: offset)
                return UInt8(fixture.hex[start..<fixture.hex.index(start, offsetBy: 2)], radix: 16)!
            }
            let values = try DiagnosticDefinitionDecoder.decode(
                response: bytes, from: #require(definition.responseAddress), using: definition)
            for (signalID, expected) in fixture.expected {
                let value = try #require(values.first { $0.signalID == signalID })
                if let expected {
                    #expect(abs(try #require(value.value) - expected) < 0.0000001)
                } else {
                    #expect(value.value == nil)
                }
            }
        }
        #expect(fixtures.count == 22)
    }

    private func editedDefinition(_ edit: (inout [String: Any]) -> Void) throws -> Data {
        let url = try #require(SSMResources.bundle?.url(
            forResource: "forester-research", withExtension: "json", subdirectory: "DiagnosticCandidates"))
        var document = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var entries = try #require(document["entries"] as? [[String: Any]])
        var definition = try #require(entries[0]["definition"] as? [String: Any])
        edit(&definition)
        entries[0]["definition"] = definition
        document["entries"] = entries
        return try JSONSerialization.data(withJSONObject: document)
    }

    @Test func missingReplyAddressAndWrongReplyPrefixCannotBecomeSelections() throws {
        let missingReply = try editedDefinition { $0["responseAddress"] = NSNull() }
        #expect(throws: DiagnosticTransportError.self) { try DiagnosticCandidateCatalog(data: missingReply) }
        let wrongPrefix = try editedDefinition { $0["responsePrefix"] = [0x62, 0, 0] }
        #expect(throws: DiagnosticTransportError.self) { try DiagnosticCandidateCatalog(data: wrongPrefix) }
    }

    @Test func catalogCannotPromoteDebugYearsIntoVerifiedApplicability() throws {
        let qualified = try editedDefinition { definition in
            var scope = definition["applicability"] as! [String: Any]
            scope["modelYears"] = [2017]
            definition["applicability"] = scope
        }
        #expect(throws: DiagnosticCandidateCatalogError.self) { try DiagnosticCandidateCatalog(data: qualified) }
        let verified = try editedDefinition { definition in
            var verification = definition["verification"] as! [String: Any]
            verification["status"] = "verified"
            definition["verification"] = verification
        }
        #expect(throws: DiagnosticCandidateCatalogError.self) { try DiagnosticCandidateCatalog(data: verified) }
    }

    @Test func invalidImportedAddressesAreRejectedBeforeSelectingAReadRoute() throws {
        let data = try editedDefinition { $0["requestAddress"] = 0x800 }
        let document = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let entries = try #require(document["entries"] as? [[String: Any]])
        let encoded = try JSONSerialization.data(withJSONObject: #require(entries[0]["definition"]))
        let definition = try JSONDecoder().decode(DiagnosticCommandDefinition.self, from: encoded)
        #expect(throws: DiagnosticTransportError.self) { try definition.mode22ReadEndpoint() }
    }

    @Test func sensorIdentifierRouteCannotAcquireALiveReadPolicy() throws {
        // Synthetic corruption: the first (pressure) entry keeps liveRead but
        // its route is changed to the TPMS identifier request.
        let data = try editedDefinition {
            $0["request"] = [0x22, 0x10, 0x28]
            $0["responsePrefix"] = [0x62, 0x10, 0x28]
        }
        #expect(throws: DiagnosticCandidateCatalogError.self) { try DiagnosticCandidateCatalog(data: data) }
    }
}
