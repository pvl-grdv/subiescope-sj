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

    @Test func tirePressureReadsRequireTheMatchingModuleAndKeepEmptySlots() throws {
        let set = try #require(tireFixture().foresterSJComparisons.first)
        #expect(set.kind == .tirePressure)
        #expect(set.reads.map(\.definition.request) == [[0x22, 0x10, 0x21], [0x22, 0x10, 0x22]])
        let target = set.target
        let valid = try target.identify(reply: .init(responseID: 0x75B, payload: [0x62, 0xF1, 0, 0xAA, 1, 2]))
        #expect(set.identifiedECU(from: valid) == [0xAA, 1, 2])
        let other = try target.identify(reply: .init(responseID: 0x75B, payload: [0x62, 0xF1, 0, 0xAB, 1, 2]))
        #expect(set.identifiedECU(from: other) == nil)

        let states = try set.reads[0].decodeSignals(.init(responseID: 0x75B,
            payload: [0x62, 0x10, 0x21, 0x0F, 0x03, 0x00, 0x0B]))
        #expect(states.map(\.enumerationLabel) == ["Normal", "Low battery", nil, "Wake"])
        let pressure = try set.reads[1].decodeSignals(.init(responseID: 0x75B,
            payload: [0x62, 0x10, 0x22, 0x90, 0x96, 0x00, 0xA4]))
        #expect(pressure.map(\.signalID) == ["6", "7", "8", "9"])
        #expect(pressure.map(\.rawValue) == [144, 150, 0, 164])
        #expect(pressure[2].value == nil)
        #expect(abs((try #require(pressure[1].value)) - 206.85) < 0.000001)
        #expect(pressure[1].unit == "kPa")
        #expect(throws: DiagnosticTransportError.self) {
            try set.reads[1].decodeSignals(.init(responseID: 0x77E, payload: [0x62, 0x10, 0x22, 0, 0, 0, 0]))
        }
        #expect(throws: DiagnosticDefinitionError.self) {
            try set.reads[1].decodeSignals(.init(responseID: 0x75B, payload: [0x62, 0x10, 0x22, 0, 0, 0]))
        }
        #expect(try tireFixture(replyID: 0x77E).foresterSJComparisons.isEmpty)
        #expect(try tireFixture(scaling: 10).foresterSJComparisons.isEmpty)
        #expect(try tireFixture(missingSlot: true).foresterSJComparisons.isEmpty)
    }

    @Test func tirePressureSnapshotKeepsMissingSlotAndMeasurementTime() throws {
        let comparison = try #require(tireFixture().foresterSJComparisons.first)
        let pressure = comparison.reads[1]
        let measuredAt = Date(timeIntervalSince1970: 120)
        let reply = DiagnosticReply(responseID: 0x75B,
                                    payload: [0x62, 0x10, 0x22, 0x90, 0x96, 0x00, 0xA4],
                                    receivedAt: measuredAt)
        let rows = try pressure.decodeSignals(reply).compactMap { signal -> DiagnosticSnapshot.Row? in
            guard let value = signal.value else { return nil }
            return .init(label: "Localized slot", value: "Localized pressure",
                         measurement: .init(id: pressure.measurementID(for: signal), value: value,
                                            unit: signal.unit, measuredAt: measuredAt))
        }
        let report = DiagnosticSnapshot.Report(id: comparison.kind.reportID, section: .checks,
                                               title: comparison.kind.title, capturedAt: measuredAt, rows: rows)
        let snapshot = DiagnosticSnapshot(id: UUID(), vehicle: .init(name: "Synthetic Forester"), reports: [report])
        let reading = try #require(SSM4TirePressureReading(snapshot: snapshot))
        #expect(reading.capturedAt == measuredAt)
        #expect(reading.pressureKPa.count == 4)
        #expect(abs((try #require(reading.pressureKPa[0])) - 198.576) < 0.000001)
        #expect(abs((try #require(reading.pressureKPa[1])) - 206.85) < 0.000001)
        #expect(reading.pressureKPa[2] == nil)
        #expect(abs((try #require(reading.pressureKPa[3])) - 226.156) < 0.000001)
        #expect(SSM4TirePressureReading(snapshot: .init(id: UUID(), vehicle: snapshot.vehicle, reports: [])) == nil)
    }

    private func tireFixture(replyID: UInt32 = 0x75B, scaling: Int = 13790,
                             missingSlot: Bool = false) throws -> SSM4ReferenceCatalog {
        let stateNames = ["00": "-", "01": "Learn", "03": "Low battery", "05": "Off",
                          "07": "Re-measure", "0B": "Wake", "0F": "Normal"]
        let rows: [[String: Any]] = (2...9).compactMap { channel in
            let pressure = channel >= 6
            if missingSlot && channel == 9 { return nil }
            let slot = channel - (pressure ? 5 : 1)
            let patterns: [[String: Any]] = pressure ? [] : stateNames.map {
                ["attributes": ["Value": "$" + $0.key], "label": $0.value]
            }
            return ["channel_id": String(channel), "pid": pressure ? "$1022" : "$1021",
                    "label": "Tire \(slot)", "unit": pressure ? "kPa" : "",
                    "attributes": ["ByteLength": "4", "BytePos": String(slot), "BitPos": "7",
                                   "BitSize": "8", "ConvMethod": pressure ? "2" : "1", "Endian": "0",
                                   "Sign": "0", "Significant": pressure ? "1" : "0",
                                   "LsbMul": pressure ? String(scaling) : "1",
                                   "LsbDiv": pressure ? "1000" : "1", "Offset": "0"],
                    "conditions": [], "patterns": patterns, "variableScaling": []]
        }
        let json: [String: Any] = ["schema_version": 1, "profile": "NA-Forester-17MY", "ecus": [
            ["id": "12071", "system": "Synthetic Tire Pressure Monitor", "dtm": rows, "dtc": [],
             "sourceTables": ["DataMonitorDb": "12071_DTM.xml"],
             "identityPatterns": [["mask": [255, 255, 255], "value": [0xAA, 1, 2]]],
             "route": ["componentID": "801", "parameterID": "101", "handler": "CMD_FhiCan.dll",
                       "requestID": 0x753, "responseID": replyID, "protocolID": 6, "bitRate": 500_000,
                       "connectFlags": 0, "transmitFlags": 0x40]]]]
        return try JSONDecoder().decode(SSM4ReferenceCatalog.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func regionalXMLResolvesTheFourExactReadPlans() throws {
        guard let source = ProcessInfo.processInfo.environment["SSM4_TEST_SOURCE"] else { return }
        let installation = try SSM4Installation(sourceURL: URL(fileURLWithPath: source))
        let catalog = try installation.catalog(for: #require(installation.preferredProfile).id)
        let sets = catalog.foresterSJComparisons
        #expect(sets.map(\.kind) == [.charging, .cvt, .brakes, .tirePressure])
        #expect(sets.map { $0.target.endpoint.requestID } == [0x7E0, 0x7E1, 0x7B0, 0x753])
        #expect(sets.map { $0.reads.count } == [4, 1, 4, 2])
        #expect(sets[0].reads.last?.definition.request == [0x22, 0x11, 0x37])
        let atf = try sets[1].reads[0].decode(.init(responseID: 0x7E9, payload: [0x62, 0x10, 0xD2, 0x5A]))
        #expect(atf.value == 40)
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
