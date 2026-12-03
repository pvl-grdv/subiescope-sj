import Foundation
import Testing
@testable import SSMKit

@Suite("Offline CAN profile and decoding")
struct CANDecoderTests {
    @Test func bundledProfilePreservesExactSourceAndUnknowns() throws {
        let profile = try CANProfile.upstreamForesterSJ()
        #expect(profile.messages.count == 28)
        #expect(profile.messages.reduce(0) { $0 + $1.signals.count } == 145)
        #expect(profile.messages.flatMap(\.signals).filter { $0.byteOrder == .bigEndian }.count == 5)
        #expect(profile.modelYears == [2017, 2018])
        #expect(profile.provenance.allSatisfy { $0.revision == "341fb3d99334f1245018d89ca6aae981f07a63ae" && $0.license == "MIT" })
        #expect(profile.messages.first { $0.id == 0x149 }?.signals.isEmpty == true)
        #expect(profile.messages.first { $0.id == 0x362 }?.signals.isEmpty == true)
        #expect(profile.messages.first { $0.id == 0x360 }?.signals.first { $0.name == "Oil_Temp" }?.unit == nil)
        #expect(profile.messages.first { $0.id == 0x0D1 }?.dlc == 4)
    }

    @Test func motorolaNegativeIsSignedBeforeScaling() throws {
        let decoder = try CANDecoder(profile: CANProfile.foresterSJ())
        // Hand-constructed big-endian signed -100 (FF9C), then × 0.1 = -10 degrees.
        let result = decoder.decode(.init(interface: "can0", messageID: 0x002,
                                          payload: [0xFF, 0x9C, 0, 0, 0, 0, 0, 0]))
        guard case .decoded(_, let signals) = result else { Issue.record("Expected decoding"); return }
        let angle = try #require(signals.first { $0.definition.name == "Steering_Angle" })
        #expect(angle.rawBits == 0xFF9C)
        #expect(angle.rawValue == -100)
        #expect(angle.value == -10)
        #expect(angle.definition.unit == "degree")
    }

    @Test func motorolaNonByteAlignedCrossesFromBitZeroToNextByteMSB() throws {
        let signal = CANSignalDefinition(name: "angle", startBit: 4, bitLength: 10,
            byteOrder: .bigEndian, isSigned: true, factor: 0.25, offset: 1)
        let profile = Self.profile([.init(id: 0x100, name: "A", dlc: 2, signals: [signal])])
        // Selected bits are 11010 11010 = 858 unsigned, -166 signed; -166/4+1=-40.5.
        let result = try CANDecoder(profile: profile).decode(.init(interface: "can0", messageID: 0x100, payload: [0x1A, 0xD0]))
        guard case .decoded(_, let values) = result else { Issue.record("Expected decoding"); return }
        #expect(values[0].rawBits == 858)
        #expect(values[0].rawValue == -166)
        #expect(values[0].value == -40.5)
    }

    @Test func intelSignedFieldsAndEnumUseRawInteger() throws {
        let decoder = try CANDecoder(profile: CANProfile.foresterSJ())
        // Sensor bits 29...39 are all ones, signed -1; factor -1 produces +1.
        // Angle bytes E8 03 encode +1000 and source factor -0.033 produces -33.
        let result = decoder.decode(.init(interface: "can0", messageID: 0x371,
            payload: [0, 0, 0, 0xE0, 0xFF, 0xE8, 0x03, 0]))
        guard case .decoded(_, let values) = result else { Issue.record("Expected decoding"); return }
        #expect(values.first { $0.definition.name == "Steer_Torque_Sensor" }?.value == 1)
        #expect(values.first { $0.definition.name == "Steering_Angle" }?.value == -33)
        let gear = decoder.decode(.init(interface: "can0", messageID: 0x148, payload: [0, 0, 0, 0, 0, 0, 0x0E, 0]))
        guard case .decoded(_, let gears) = gear else { Issue.record("Expected gear decoding"); return }
        #expect(gears.first { $0.definition.name == "Gear" }?.enumLabel == "R")
    }

    @Test func temperatureAndWheelScaleDoNotInventUnits() throws {
        let decoder = try CANDecoder(profile: CANProfile.upstreamForesterSJ())
        let temperatures = decoder.decode(.init(interface: "can0", messageID: 0x360,
            payload: [0, 0, 130, 128, 0, 0, 0, 0]))
        guard case .decoded(_, let values) = temperatures else { Issue.record("Expected decoding"); return }
        #expect(values.first { $0.definition.name == "Oil_Temp" }?.value == 90)
        #expect(values.first { $0.definition.name == "Coolant_Temp" }?.value == 88)
        #expect(values.allSatisfy { $0.definition.unit == nil })
        let wheels = decoder.decode(.init(interface: "can0", messageID: 0x0D4,
            payload: [0xE8, 0x03, 0xD0, 0x07, 0xB8, 0x0B, 0xA0, 0x0F]))
        guard case .decoded(_, let speeds) = wheels else { Issue.record("Expected decoding"); return }
        #expect(abs(speeds[0].value - 59.2) < 0.000001)
        #expect(abs(speeds[1].value - 118.4) < 0.000001)
        #expect(speeds.map(\.definition.name) == ["FL", "FR", "RL", "RR"])
    }

    @Test func exactLengthAndExtendedIdentityAreRequired() throws {
        let decoder = try CANDecoder(profile: CANProfile.upstreamForesterSJ())
        #expect(decoder.decode(.init(interface: "can0", messageID: 0x0D3, payload: Array(repeating: 0, count: 7)))
                == .lengthMismatch(expected: 8, actual: 7))
        #expect(decoder.decode(.init(interface: "can0", messageID: 0x150, payload: [0, 0]))
                == .lengthMismatch(expected: 8, actual: 2))
        #expect(decoder.decode(.init(interface: "can0", messageID: 0x140, isExtended: true,
                                    payload: Array(repeating: 0, count: 8))) == .unknownMessage)
        #expect(decoder.decode(.init(interface: "can0", messageID: 0x777, payload: [])) == .unknownMessage)
    }

    @Test func rangeWarningsNeverClampAndZeroZeroIsUnspecified() throws {
        let signals = [CANSignalDefinition(name: "limited", startBit: 0, bitLength: 8, minimum: 0, maximum: 10),
                       CANSignalDefinition(name: "unspecified", startBit: 8, bitLength: 8, minimum: 0, maximum: 0)]
        let decoder = try CANDecoder(profile: Self.profile([.init(id: 0x100, name: "A", dlc: 2, signals: signals)]))
        guard case .decoded(_, let values) = decoder.decode(.init(interface: "can0", messageID: 0x100, payload: [200, 200])) else {
            Issue.record("Expected decoding"); return
        }
        #expect(values.map(\.value) == [200, 200])
        #expect(values.map(\.isOutsideDeclaredRange) == [true, false])
    }

    @Test func invalidBitGeometryAndScalingAreRejectedBeforeDecoding() {
        let bad = [CANSignalDefinition(name: "bad", startBit: 0, bitLength: 0, isSigned: true),
                   CANSignalDefinition(name: "bad", startBit: 64, bitLength: 1),
                   CANSignalDefinition(name: "bad", startBit: 7, bitLength: 10, byteOrder: .bigEndian),
                   CANSignalDefinition(name: "bad", startBit: 0, bitLength: 8, factor: .greatestFiniteMagnitude),
                   CANSignalDefinition(name: "bad", startBit: 0, bitLength: 8, minimum: 2, maximum: 1)]
        for signal in bad {
            #expect(throws: CANImportError.self) {
                try CANDecoder(profile: Self.profile([.init(id: 0x100, name: "A", dlc: 1, signals: [signal])]))
            }
        }
    }

    @Test func shortLayoutRequiresEveryFieldToFit() {
        let lastByte = CANSignalDefinition(name: "last byte", startBit: 8, bitLength: 8)
        let message = CANMessageDefinition(id: 0x100, name: "A", dlc: 2, signals: [lastByte], shortDLC: 1)
        #expect(throws: CANImportError.self) {
            try CANDecoder(profile: Self.profile([message]))
        }
    }

    static func profile(_ messages: [CANMessageDefinition]) -> CANProfile {
        .init(id: "synthetic", name: "Synthetic fixture", platform: "none", modelYears: [],
              verification: "Synthetic, never a car capture", messages: messages)
    }
}
