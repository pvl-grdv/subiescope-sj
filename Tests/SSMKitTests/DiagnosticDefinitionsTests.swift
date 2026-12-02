import Foundation
import Testing
@testable import SSMKit

@Suite("Qualified diagnostic definitions (offline)")
struct DiagnosticDefinitionsTests {
    // The three Forester examples below adapt OBDb contributors' definitions,
    // CC BY-SA 4.0, Subaru-Forester dc607d172e52c4d575463457e0ff19828b982e0a:
    // https://github.com/OBDb/Subaru-Forester/blob/dc607d172e52c4d575463457e0ff19828b982e0a/signalsets/v3/default.json
    // Changes: Swift representation and explicit candidate metadata. Payloads
    // are hand-constructed test inputs, not captures or evidence of car support.
    private let source = DiagnosticSourceProvenance(
        sourceURL: "https://github.com/OBDb/Subaru-Forester/blob/dc607d172e52c4d575463457e0ff19828b982e0a/signalsets/v3/default.json",
        revision: "dc607d172e52c4d575463457e0ff19828b982e0a",
        license: "CC-BY-SA-4.0", attribution: "OBDb contributors")

    private func command(
        id: String = "test.definition", request: [UInt8] = [0x22, 0x10, 0x22],
        responsePrefix: [UInt8] = [0x62, 0x10, 0x22],
        requestAddress: UInt32? = 0x753, responseAddress: UInt32? = 0x75B,
        signals: [DiagnosticSignalDefinition], exactDataLength: Int? = nil,
        applicability: DiagnosticApplicability = .init(),
        verification: DiagnosticVerification = .init()
    ) -> DiagnosticCommandDefinition {
        DiagnosticCommandDefinition(
            id: id, name: "Offline fixture", protocolName: "uds-on-isotp",
            requestAddress: requestAddress, responseAddress: responseAddress,
            request: request, responsePrefix: responsePrefix, signals: signals,
            exactDataLength: exactDataLength, provenance: [source],
            applicability: applicability, verification: verification)
    }

    private func pressures() -> DiagnosticCommandDefinition {
        let ids = ["FORESTER_TP_FL", "FORESTER_TP_FR", "FORESTER_TP_RR", "FORESTER_TP_RL"]
        return command(id: "obdb.forester.753.1022", signals: ids.enumerated().map { index, id in
            DiagnosticSignalDefinition(
                id: id, name: id, byteOffset: index, bitWidth: 8,
                scaling: .init(divisor: 5), unit: "psi", maximum: 51,
                nullBounds: .init(atOrBelow: 0))
        })
    }

    @Test func fourPressureBytesKeepWheelOrderAndZeroIsNull() throws {
        let values = try DiagnosticDefinitionDecoder.decode(
            response: [0x62, 0x10, 0x22, 0, 150, 151, 175], using: pressures())
        #expect(values.map(\.signalID) == ["FORESTER_TP_FL", "FORESTER_TP_FR", "FORESTER_TP_RR", "FORESTER_TP_RL"])
        #expect(values.map(\.rawValue) == [0, 150, 151, 175])
        #expect(values.map(\.value) == [nil, 30, 30.2, 35])
        #expect(values.allSatisfy { $0.unit == "psi" })
    }

    @Test func four24BitSensorIdentifiersAreNotTruncatedTo16Bits() throws {
        let definition = command(
            id: "obdb.forester.753.1028", request: [0x22, 0x10, 0x28],
            responsePrefix: [0x62, 0x10, 0x28],
            signals: (0..<4).map { index in
                .init(id: "FORESTER_TID\(index + 1)", name: "Tire identifier",
                      byteOffset: index * 3, bitWidth: 24, maximum: 16_777_215)
            })
        let values = try DiagnosticDefinitionDecoder.decode(
            response: [0x62, 0x10, 0x28, 0, 0, 1, 0x12, 0x34, 0x56,
                       0xAB, 0xCD, 0xEF, 0xFF, 0xFF, 0xFF], using: definition)
        #expect(values.map(\.rawValue) == [1, 1_193_046, 11_259_375, 16_777_215])
        #expect(values.map(\.value) == [1, 1_193_046, 11_259_375, 16_777_215])
    }

    @Test func steeringAngleUsesSignedTwosComplement() throws {
        let definition = command(
            id: "obdb.forester.7B0.1029", request: [0x22, 0x10, 0x29],
            responsePrefix: [0x62, 0x10, 0x29], requestAddress: 0x7B0, responseAddress: 0x7B8,
            signals: [.init(id: "FORESTER_STEER_ANGLE", name: "Steering wheel angle",
                            bitWidth: 16, signed: true, unit: "degrees",
                            minimum: -32_767, maximum: 32_767)])
        let values = try DiagnosticDefinitionDecoder.decode(
            response: [0x62, 0x10, 0x29, 0xFF, 0x9C], from: 0x7B8, using: definition)
        #expect(values.first?.rawValue == -100)
        #expect(values.first?.value == -100)
    }

    @Test func truncatedMultiSignalResponseFailsAsAWhole() {
        #expect(throws: DiagnosticDefinitionError.insufficientData(expectedAtLeast: 4, actual: 3)) {
            try DiagnosticDefinitionDecoder.decode(
                response: [0x62, 0x10, 0x22, 150, 151, 175], using: pressures())
        }
    }

    @Test func wrongServiceWrongIdentifierAndNegativeResponseAreRejected() {
        let invalidResponses: [[UInt8]] = [[], [0x62, 0x10], [0x62, 0x10, 0x28, 1, 2, 3, 4],
                                         [0x7F, 0x22, 0x31], [0x61, 0x10, 0x22, 1, 2, 3, 4]]
        for response in invalidResponses {
            #expect(throws: DiagnosticDefinitionError.self) {
                try DiagnosticDefinitionDecoder.decode(response: response, using: pressures())
            }
        }
    }

    @Test func sourceWithoutReceiveAddressCannotPassAddressCheckedDecoding() {
        let definition = command(responseAddress: nil,
                                 signals: [.init(id: "v", name: "Value", bitWidth: 8)])
        #expect(throws: DiagnosticDefinitionError.missingResponseAddress) {
            try DiagnosticDefinitionDecoder.decode(response: [0x62, 0x10, 0x22, 1], from: 0x75B, using: definition)
        }
        #expect(throws: DiagnosticDefinitionError.unexpectedResponseAddress(expected: 0x75B, actual: 0x7B8)) {
            try DiagnosticDefinitionDecoder.decode(
                response: [0x62, 0x10, 0x22, 1, 2, 3, 4], from: 0x7B8, using: pressures())
        }
    }

    @Test func minimumSpanAllowsUninterpretedTrailingBytesButExplicitLengthIsExact() throws {
        let signal = DiagnosticSignalDefinition(id: "v", name: "Value", bitWidth: 8)
        let values = try DiagnosticDefinitionDecoder.decode(
            response: [0x62, 0x10, 0x22, 42, 0xAA], using: command(signals: [signal]))
        #expect(values.first?.value == 42)
        #expect(throws: DiagnosticDefinitionError.unexpectedDataLength(expected: 1, actual: 2)) {
            try DiagnosticDefinitionDecoder.decode(response: [0x62, 0x10, 0x22, 42, 0xAA],
                                                   using: command(signals: [signal], exactDataLength: 1))
        }
    }

    @Test func explicitResponsePrefixSupportsOtherDiagnosticServices() throws {
        let definition = command(request: [0x21, 0x01], responsePrefix: [0x61, 0x01],
                                 signals: [.init(id: "v", name: "Value", bitWidth: 8)])
        let values = try DiagnosticDefinitionDecoder.decode(response: [0x61, 0x01, 42], using: definition)
        #expect(values.first?.value == 42)
    }

    @Test func bitFieldsUseMSBFirstOffsetsAcrossByteBoundary() throws {
        let definition = command(signals: [
            .init(id: "state", name: "State", byteOffset: 1, bitOffset: 5, bitWidth: 6,
                  enumeration: [54: "fault"]),
            .init(id: "flag", name: "Flag", byteOffset: 0, bitOffset: 7, bitWidth: 1,
                  enumeration: [0: "off", 1: "on"])
        ])
        let values = try DiagnosticDefinitionDecoder.decode(
            response: [0x62, 0x10, 0x22, 1, 0b10110110, 0b11001010], using: definition)
        #expect(values.map(\.rawValue) == [54, 1])
        #expect(values.map(\.enumerationLabel) == ["fault", "on"])
    }

    @Test func littleEndianAndUnsigned32BitValuesRemainExact() throws {
        let definition = command(signals: [
            .init(id: "u24", name: "Unsigned24", bitWidth: 24, byteOrder: .littleEndian),
            .init(id: "s32", name: "Signed32", byteOffset: 3, bitWidth: 32,
                  signed: true, byteOrder: .littleEndian),
            .init(id: "u32", name: "Unsigned32", byteOffset: 7, bitWidth: 32)
        ])
        let values = try DiagnosticDefinitionDecoder.decode(
            response: [0x62, 0x10, 0x22, 0x56, 0x34, 0x12, 0, 0, 0, 0x80,
                       0xFF, 0xFF, 0xFF, 0xFF], using: definition)
        #expect(values.map(\.rawValue) == [1_193_046, -2_147_483_648, 4_294_967_295])
        #expect(values.map(\.value) == [1_193_046, -2_147_483_648, 4_294_967_295])
    }

    @Test func nullThresholdsApplyInclusivelyAfterScaling() throws {
        let definition = command(signals: [
            .init(id: "temperature", name: "Temperature", bitWidth: 8,
                  scaling: .init(multiplier: 2, divisor: 5, offset: -40),
                  minimum: -39, maximum: 39, nullBounds: .init(atOrBelow: -40, atOrAbove: 40),
                  enumeration: [0: "missing", 5: "cold"])
        ])
        let cases: [(UInt8, Double?)] = [(0, nil), (5, -38), (195, 38), (200, nil), (255, nil)]
        for (raw, expected) in cases {
            let values = try DiagnosticDefinitionDecoder.decode(
                response: [0x62, 0x10, 0x22, raw], using: definition)
            #expect(values.first?.value == expected)
            if raw == 0 { #expect(values.first?.enumerationLabel == nil) }
            if raw == 5 { #expect(values.first?.enumerationLabel == "cold") }
        }
    }

    @Test func validRangeDoesNotClampAnOutOfRangeReading() {
        let definition = command(signals: [.init(id: "v", name: "Value", bitWidth: 8, maximum: 100)])
        #expect(throws: DiagnosticDefinitionError.valueOutOfRange(signalID: "v", value: 101)) {
            try DiagnosticDefinitionDecoder.decode(response: [0x62, 0x10, 0x22, 101], using: definition)
        }
    }

    @Test func invalidLayoutsAndArithmeticFailWithoutIntegerTraps() {
        let malformed: [DiagnosticSignalDefinition] = [
            .init(id: "v", name: "Value", byteOffset: -1, bitWidth: 8),
            .init(id: "v", name: "Value", byteOffset: Int.max, bitWidth: 32),
            .init(id: "v", name: "Value", bitOffset: 8, bitWidth: 8),
            .init(id: "v", name: "Value", bitWidth: 0),
            .init(id: "v", name: "Value", bitWidth: 33),
            .init(id: "v", name: "Value", bitOffset: 1, bitWidth: 16, byteOrder: .littleEndian),
            .init(id: "v", name: "Value", bitWidth: 8, scaling: .init(divisor: 0)),
            .init(id: "v", name: "Value", bitWidth: 8, scaling: .init(multiplier: .infinity)),
            .init(id: "v", name: "Value", bitWidth: 8, minimum: .nan),
            .init(id: "v", name: "Value", bitWidth: 8, minimum: 2, maximum: 1),
            .init(id: "v", name: "Value", bitWidth: 8, nullBounds: .init(atOrBelow: 10, atOrAbove: 5)),
            .init(id: "v", name: "Value", bitWidth: 8, enumeration: [256: "invalid"])
        ]
        for signal in malformed {
            #expect(throws: DiagnosticDefinitionError.self) {
                try DiagnosticDefinitionDecoder.decode(response: [0x62, 0x10, 0x22, 0], using: command(signals: [signal]))
            }
        }
        #expect(throws: DiagnosticDefinitionError.self) {
            try DiagnosticDefinitionCatalog(definitions: [command(
                signals: [.init(id: "v", name: "Value", bitWidth: 16)], exactDataLength: 1)])
        }
    }

    @Test func scalingOverflowIsReportedInsteadOfReturningInfinity() {
        let definition = command(signals: [.init(
            id: "v", name: "Value", bitWidth: 32, scaling: .init(multiplier: .greatestFiniteMagnitude))])
        #expect(throws: DiagnosticDefinitionError.nonFiniteValue(signalID: "v")) {
            try DiagnosticDefinitionDecoder.decode(
                response: [0x62, 0x10, 0x22, 0xFF, 0xFF, 0xFF, 0xFF], using: definition)
        }
    }

    private var scope: DiagnosticApplicability {
        .init(models: ["Fixture car"], modelYears: [2017], ecuIdentifiers: ["SYNTHETIC-ECU-A"],
              calibrationIdentifiers: ["SYNTHETIC-CAL-A"])
    }

    private func context(year: Int? = 2017, ecu: String? = "SYNTHETIC-ECU-A",
                         calibration: String? = "SYNTHETIC-CAL-A") -> DiagnosticECUContext {
        .init(protocolName: "uds-on-isotp", requestAddress: 0x753, responseAddress: 0x75B,
              model: "Fixture car", modelYear: year, ecuIdentifier: ecu, calibrationIdentifier: calibration)
    }

    @Test func modelLabelAndDebugYearCannotCreatePositiveSupport() throws {
        let definition = command(
            signals: [.init(id: "v", name: "Value", bitWidth: 8)],
            applicability: .init(models: ["Fixture car"], notes: "Source dbgfilter includes 2017; not a support list."))
        let catalog = try DiagnosticDefinitionCatalog(definitions: [definition])
        #expect(catalog.candidates(for: context()).count == 1)
        #expect(catalog.matching(context: context()).isEmpty)
        #expect(catalog.verifiedDefinitions(for: context()).isEmpty)
    }

    @Test func unknownOrDifferentYearECUAndCalibrationDoNotMatchVerifiedDefinitions() throws {
        let definition = command(
            signals: [.init(id: "v", name: "Value", bitWidth: 8)], applicability: scope,
            verification: .init(status: .verified, evidenceReferences: ["synthetic-test-evidence-only"]))
        let catalog = try DiagnosticDefinitionCatalog(definitions: [definition])
        #expect(catalog.verifiedDefinitions(for: context()).map(\.id) == ["test.definition"])
        for identity in [context(year: nil), context(ecu: nil), context(calibration: nil),
                         context(year: 2018), context(ecu: "SYNTHETIC-ECU-B"),
                         context(calibration: "SYNTHETIC-CAL-B")] {
            #expect(catalog.verifiedDefinitions(for: identity).isEmpty)
        }
    }

    @Test func verificationStatusNeedsEvidenceAndDoesNotOverrideMissingScope() throws {
        let signal = DiagnosticSignalDefinition(id: "v", name: "Value", bitWidth: 8)
        let catalog = try DiagnosticDefinitionCatalog(definitions: [
            command(id: "candidate", signals: [signal], applicability: scope),
            command(id: "source-reported", signals: [signal], applicability: scope,
                    verification: .init(status: .upstreamReported, evidenceReferences: ["test-report"])),
            command(id: "no-evidence", signals: [signal], applicability: scope,
                    verification: .init(status: .verified)),
            command(id: "no-scope", signals: [signal],
                    verification: .init(status: .verified, evidenceReferences: ["test-report"]))
        ])
        #expect(catalog.matching(context: context()).count == 3)
        #expect(catalog.verifiedDefinitions(for: context()).isEmpty)
    }

    @Test func competingFormulasRemainDistinctWithoutPriorityOrAveraging() throws {
        // Exact formula difference: Forester 7A2/0023 uses U16 kPa; the bundled
        // SubieScope 4a08db22e51de1ec46a7f752b84daebfe2552b65 catalog uses U16*10.
        // The latter's original per-model OBDb revision is unknown. Neither
        // fixture claims that either formula is correct for a real ECU.
        let forester = command(id: "forester-formula", request: [0x22, 0, 0x23],
                               responsePrefix: [0x62, 0, 0x23], requestAddress: 0x7A2, responseAddress: 0x7AA,
                               signals: [
                                .init(id: "FORESTER_FRP", name: "Fuel rail pressure", bitWidth: 16,
                                      unit: "kilopascal", maximum: 65_535)
                               ], applicability: scope)
        let alternative = DiagnosticCommandDefinition(
            id: "merged-formula", name: "Merged source variant", protocolName: "uds-on-isotp",
            requestAddress: 0x7A2, responseAddress: 0x7AA, request: [0x22, 0, 0x23],
            responsePrefix: [0x62, 0, 0x23], signals: [
                .init(id: "pressure", name: "Pressure", bitWidth: 16,
                      scaling: .init(multiplier: 10), unit: "kilopascal")
            ], provenance: [.init(
                sourceURL: "https://github.com/marvin-socialista/subiescope/blob/4a08db22e51de1ec46a7f752b84daebfe2552b65/Sources/SSMKit/Resources/ExtendedPIDs/subaru_mode22.json",
                revision: "4a08db22e51de1ec46a7f752b84daebfe2552b65", license: "CC-BY-SA-4.0",
                attribution: "OBDb contributors; SubieScope normalization",
                notes: "Original contributing OBDb revisions were not retained.")], applicability: scope)
        let catalog = try DiagnosticDefinitionCatalog(definitions: [forester, alternative])
        let identity = DiagnosticECUContext(
            protocolName: "uds-on-isotp", requestAddress: 0x7A2, responseAddress: 0x7AA,
            model: "Fixture car", modelYear: 2017, ecuIdentifier: "SYNTHETIC-ECU-A",
            calibrationIdentifier: "SYNTHETIC-CAL-A")
        #expect(catalog.matching(context: identity).map(\.id) == ["forester-formula", "merged-formula"])
        #expect(catalog.verifiedDefinitions(for: identity).isEmpty)
        let values = try catalog.definitions.map {
            try DiagnosticDefinitionDecoder.decode(response: [0x62, 0, 0x23, 0, 100], using: $0).first?.value
        }
        #expect(values == [100, 1000])
    }

    @Test func duplicateIdentityFailsInsteadOfDiscardingAVariant() {
        #expect(throws: DiagnosticDefinitionError.duplicateDefinitionID("obdb.forester.753.1022")) {
            try DiagnosticDefinitionCatalog(definitions: [pressures(), pressures()])
        }
        let signal = DiagnosticSignalDefinition(id: "same", name: "Value", bitWidth: 8)
        #expect(throws: DiagnosticDefinitionError.duplicateSignalID(definitionID: "test.definition", signalID: "same")) {
            try DiagnosticDefinitionCatalog(definitions: [command(signals: [signal, signal])])
        }
    }

    @Test func codableRoundTripPreservesQualificationProvenanceAndOffsets() throws {
        let original = pressures()
        let bytes = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(DiagnosticCommandDefinition.self, from: bytes)
        let catalog = try DiagnosticDefinitionCatalog(definitions: [decoded])
        #expect(catalog.definitions == [original])
        #expect(try DiagnosticDefinitionDecoder.decode(
            response: [0x62, 0x10, 0x22, 150, 151, 152, 153], using: decoded).map(\.value) == [30, 30.2, 30.4, 30.6])
    }
}
