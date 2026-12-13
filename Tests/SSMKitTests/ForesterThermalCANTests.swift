import Foundation
import Testing
@testable import SSMKit

@Suite("Forester NA MY2017 passive ECM and TCM thermal data")
struct ForesterThermalCANTests {
    private func frame(_ id: UInt32, _ bytes: [UInt8], extended: Bool = false) -> CANFrame {
        CANFrame(interface: "can0", messageID: id, isExtended: extended, payload: bytes)
    }

    @Test func vehicleProfilesAcceptFormerSelectionsAndOnlyOfferOneForester() throws {
        #expect(OpenPortVehicleProfile.allCases.map(\.title) == ["General OBD-II", "Forester SJ"])
        for name in ["foresterSJ", "forester2017Thermal", "FORESTER2017THERMAL"] {
            let selection = try #require(OpenPortVehicleProfile(selection: name))
            #expect(selection == .foresterSJ)
            #expect(try selection.load() == CANProfile.foresterSJ())
        }
        #expect(OpenPortVehicleProfile(selection: "standardobd") == .standardOBD)
        #expect(OpenPortVehicleProfile(selection: "unknown") == nil)
    }

    @Test func restoresActiveForesterLayoutAcrossPreferenceGenerations() throws {
        for legacyAdapter in [false, true] {
            let suite = "subiescope-profile-" + UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let source = legacyAdapter ? "passiveCANProfile" : OpenPortVehicleProfile.preferenceKey
            defaults.set("forester2017Thermal", forKey: source)
            defaults.set(["can.forester.rpm"], forKey: "dashboardIDs.obd.foresterSJ")
            defaults.set(["can.forester.cvtf"], forKey: "dashboardIDs.obd.forester2017Thermal")
            defaults.set(["can.forester.oil"], forKey: "loggedIDs.obd.forester2017Thermal")
            defaults.set(["can.forester.cvtf": "°F"], forKey: "unitChoice.obd.forester2017Thermal")
            let tiles = Data([1, 2, 3])
            defaults.set(tiles, forKey: "tileConfigs.obd.forester2017Thermal")

            #expect(OpenPortVehicleProfile.restore(from: defaults, legacyPassiveAdapter: legacyAdapter) == .foresterSJ)
            let destination = ".obd" + OpenPortVehicleProfile.foresterLayoutSuffix
            #expect(defaults.stringArray(forKey: "dashboardIDs" + destination) == ["can.forester.cvtf"])
            #expect(defaults.stringArray(forKey: "loggedIDs" + destination) == ["can.forester.oil"])
            #expect(defaults.dictionary(forKey: "unitChoice" + destination) as? [String: String] == ["can.forester.cvtf": "°F"])
            #expect(defaults.data(forKey: "tileConfigs" + destination) == tiles)
            #expect(defaults.stringArray(forKey: "dashboardIDs.obd.foresterSJ") == ["can.forester.rpm"])

            defaults.set(["new-layout"], forKey: "dashboardIDs" + destination)
            #expect(OpenPortVehicleProfile.restore(from: defaults, legacyPassiveAdapter: false) == .foresterSJ)
            #expect(defaults.stringArray(forKey: "dashboardIDs" + destination) == ["new-layout"])
        }
    }

    @Test func preservesGeneralAndBroadSelectionOnUpgrade() throws {
        let suite = "subiescope-profile-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(OpenPortVehicleProfile.restore(from: defaults, legacyPassiveAdapter: false) == .standardOBD)
        defaults.set("forester2017Thermal", forKey: "passiveCANProfile")
        #expect(OpenPortVehicleProfile.restore(from: defaults, legacyPassiveAdapter: false) == .standardOBD)
        defaults.set("foresterSJ", forKey: OpenPortVehicleProfile.preferenceKey)
        defaults.set(["original-broad"], forKey: "dashboardIDs.obd.foresterSJ")
        defaults.set(["original-thermal"], forKey: "dashboardIDs.obd.forester2017Thermal")
        #expect(OpenPortVehicleProfile.restore(from: defaults, legacyPassiveAdapter: false) == .foresterSJ)
        #expect(defaults.stringArray(forKey: "dashboardIDs.obd" + OpenPortVehicleProfile.foresterLayoutSuffix) == ["original-broad"])
    }

    @Test func mergedProfileRetainsSourceProvenanceAndLegacyAPI() throws {
        let upstream = try CANProfile.upstreamForesterSJ()
        let thermal = try CANProfile.foresterSJ()
        #expect(try CANProfile.foresterSJ2017Thermal() == thermal)
        #expect(thermal.id != upstream.id)
        #expect(thermal.modelYears == upstream.modelYears)
        #expect(thermal.provenance.dropLast() == upstream.provenance[...])
        #expect(thermal.provenance.last?.revision == "thermal-v1")
        #expect(thermal.provenance.last?.license == "GPL-3.0")
        #expect(try CANProfile.load(data: JSONEncoder().encode(thermal)) == thermal)

        var baseGauges = try ForesterCANDashboard(profile: upstream)
        let tcm = frame(0x368, [0, 0x40, 0, 0x82, 0, 0, 0, 0])
        #expect(baseGauges.ingest(tcm, at: 0) == ForesterThermalReadings())
        let oil = frame(0x360, [0, 0, 100, 120, 0, 0, 8, 0])
        #expect(baseGauges.ingest(oil, at: 0) == ForesterThermalReadings())
    }

    @Test func liveFramesRemainSparseAndExpireIndependently() throws {
        var dashboard = try ForesterCANDashboard(profile: .foresterSJ2017Thermal())
        let engine = frame(0x140, [0, 0, 0xe8, 3, 0, 0, 0, 0])
        let request = frame(0x149, [0, 0, 150, 0, 0, 0, 0, 0])
        let temps = frame(0x360, [0, 0, 20, 120, 0, 0, 0x08, 0])
        let cvt = frame(0x368, [0, 0x40, 0, 130, 0, 0, 0, 0])
        #expect(dashboard.ingest(engine, at: 1).rpm == 1_000)
        let requestSample = dashboard.ingest(request, at: 1.125)
        #expect(requestSample.requestedRPM == 1_200)
        #expect(requestSample.rpm == nil)
        dashboard.ingest(temps, at: 1.25)
        let cvtSample = dashboard.ingest(cvt, at: 1.375)
        #expect(cvtSample.cvtfC == 80)
        #expect(cvtSample.oilC == nil)
        let state = dashboard.snapshot(at: 1.625)
        #expect(state.rpm == nil)
        #expect(state.requestedRPM == 1_200)
        #expect(state.oilC == -20)
        #expect(state.coolantC == 80)
        #expect(state.coldShiftRequest == true)
        #expect(state.cvtfC == 80)
        #expect(state.atOilTempCommand == true)
        #expect(dashboard.snapshot(at: 1.75).requestedRPM == nil)
        #expect(dashboard.snapshot(at: 2) == ForesterThermalReadings())
    }

    @Test func wheelSpeedsKeepTheirPositionsAndExpireWithTheSourceFrame() throws {
        var dashboard = try ForesterCANDashboard(profile: .foresterSJ())
        let wheels = frame(0x0D4, [100, 0, 200, 0, 44, 1, 144, 1])
        let readings = dashboard.ingest(wheels, at: 1)
        #expect(readings.wheelSpeedKPH == [.frontLeft: 5.92, .frontRight: 11.84,
                                         .rearLeft: 17.76, .rearRight: 23.68])
        let average = try #require(readings.speedKPH)
        #expect(abs(average - 14.8) < 0.000001)
        #expect(dashboard.ingest(frame(0x140, [0, 0, 0, 0, 0, 0, 0, 0]), at: 1.4).wheelSpeedKPH.isEmpty)
        #expect(dashboard.snapshot(at: 1.5).wheelSpeedKPH == readings.wheelSpeedKPH)
        #expect(dashboard.snapshot(at: 1.6).wheelSpeedKPH.isEmpty)

        let badFrontLeft = frame(0x0D4, [0xff, 0xff, 200, 0, 44, 1, 144, 1])
        let incomplete = dashboard.ingest(badFrontLeft, at: 2)
        #expect(incomplete.wheelSpeedKPH == [.frontRight: 11.84, .rearLeft: 17.76, .rearRight: 23.68])
        #expect(incomplete.speedKPH == nil)
        #expect(dashboard.snapshot(at: 2).speedKPH == nil)
    }

    @Test func lightingSwitchesDecodeIndependentlyAndExpireWithTheirStalkFrame() throws {
        var dashboard = try ForesterCANDashboard(profile: .foresterSJ())
        for bits: UInt8 in [0, 4, 12, 8] {
            // Set adjacent unrelated stalk bits. Only Runlights (58) and Headlights (59) contribute.
            let frame = frame(0x152, [0, 0, 0, 0, 0, 0, 0, 0xF3 | bits])
            let values = dashboard.ingest(frame, at: 1)
            #expect(values.parkingLightSwitch == (bits & 4 != 0))
            #expect(values.headlightSwitch == (bits & 8 != 0))
            #expect(values.rpm == nil && values.cvtfC == nil)
        }
        let invalid = frame(0x152, Array(repeating: 0, count: 7))
        let extended = frame(0x152, Array(repeating: 0, count: 8), extended: true)
        #expect(dashboard.ingest(invalid, at: 1.4) == ForesterThermalReadings())
        #expect(dashboard.ingest(extended, at: 1.4) == ForesterThermalReadings())
        #expect(dashboard.snapshot(at: 1.5).headlightSwitch == true)
        #expect(dashboard.snapshot(at: 1.501).parkingLightSwitch == nil)
        #expect(dashboard.snapshot(at: 1.501).headlightSwitch == nil)
    }

    @Test func passiveFeedIncludesChassisFlagsAndExcludesUncalibratedPressure() {
        #expect(Set([UInt32(0x002), 0x0D3, 0x148, 0x282]).isSubset(of: ForesterCANDashboard.broadcastMessageIDs))
        #expect(!ForesterCANDashboard.broadcastMessageIDs.contains(0x150))
    }

    @Test func steeringAndBlinkersUseOnlyTheirDefinedFields() throws {
        var dashboard = try ForesterCANDashboard(profile: .foresterSJ())
        let angle = frame(0x002, [0xFB, 0x32, 0xFF, 0, 0, 0, 0, 0])
        #expect(dashboard.ingest(angle, at: 1).steeringAngleDegrees == -123)
        let left = dashboard.ingest(frame(0x282, [0, 0, 0, 0, 0, 0x11, 0, 0]), at: 1.125)
        #expect(left.leftBlinkerFlag == true)
        #expect(left.rightBlinkerFlag == false)
        #expect(left.steeringAngleDegrees == nil)
        let right = dashboard.ingest(frame(0x282, [0, 0, 0, 0, 0, 0x21, 0, 0]), at: 1.25)
        #expect(right.leftBlinkerFlag == false)
        #expect(right.rightBlinkerFlag == true)
        #expect(dashboard.snapshot(at: 1.375).steeringAngleDegrees == -123)
        #expect(dashboard.snapshot(at: 1.625).steeringAngleDegrees == nil)
        #expect(dashboard.snapshot(at: 1.625).rightBlinkerFlag == true)
    }

    @Test func brakeFlagsAreIndependentAndAcceptBothQualifiedLengths() throws {
        var dashboard = try ForesterCANDashboard(profile: .foresterSJ())
        let short = frame(0x0D3, [0, 0, 0x20, 0, 0, 0x04, 0])
        let long = frame(0x0D3, [0, 0, 0, 0, 0, 0x44, 0, 0])
        let shortSample = dashboard.ingest(short, at: 1)
        #expect(shortSample.brakeLightFlag == true)
        #expect(shortSample.brakePedalFlag == false)
        let longSample = dashboard.ingest(long, at: 1.25)
        #expect(longSample.brakeLightFlag == false)
        #expect(longSample.brakePedalFlag == true)
        #expect(dashboard.ingest(frame(0x0D3, [0, 0, 0, 0, 0, 0], extended: false), at: 1.5) == ForesterThermalReadings())
        #expect(dashboard.ingest(frame(0x0D3, short.payload, extended: true), at: 1.625) == ForesterThermalReadings())
        #expect(dashboard.snapshot(at: 1.75).brakePedalFlag == true)
        #expect(dashboard.snapshot(at: 1.751).brakePedalFlag == nil)
    }

    @Test func selectorRetainsItsRawCodeAndUsesOnlyDeclaredLabels() throws {
        var dashboard = try ForesterCANDashboard(profile: .foresterSJ())
        let examples: [(UInt8, String?)] = [(0, "N"), (1, "D"), (6, "D"), (7, nil), (8, nil), (13, nil), (14, "R"), (15, "P")]
        for (code, label) in examples {
            let raw = frame(0x148, [0, 0, 0, 0, 0, 0, 0x20 | code, 0])
            #expect(dashboard.ingest(raw, at: 1).selectorCode == code)
            #expect(ForesterCANDashboard.selectorLabel(for: code) == label)
        }
        #expect(dashboard.snapshot(at: 1.5).selectorCode == 15)
        #expect(dashboard.snapshot(at: 1.501).selectorCode == nil)
    }

    @Test func cvtGearUsesForwardCodesInDriveAndExpiresWithTheTransmissionFrame() throws {
        var dashboard = try ForesterCANDashboard(profile: .foresterSJ())
        for code in UInt8(1)...6 {
            let driving = frame(0x148, [0x0B, 0, 0, 0, 0, 0, 0x40 | code, 0])
            #expect(dashboard.ingest(driving, at: 1).cvtGear == code)
        }
        #expect(dashboard.snapshot(at: 1.5).cvtGear == 6)
        #expect(dashboard.snapshot(at: 1.501).cvtGear == nil)

        let nonForward: [(selector: UInt8, code: UInt8)] = [(0x0B, 0), (0x0B, 7), (0x0C, 0), (0x0D, 14), (0x0E, 15), (0x0E, 6), (0, 6)]
        for (index, state) in nonForward.enumerated() {
            let time = Double(index) + 2
            let driving = frame(0x148, [0x0B, 0, 0, 0, 0, 0, 0x46, 0])
            #expect(dashboard.ingest(driving, at: time).cvtGear == 6)
            let other = frame(0x148, [state.selector, 0, 0, 0, 0, 0, 0x40 | state.code, 0])
            #expect(dashboard.ingest(other, at: time + 0.25).cvtGear == nil)
            #expect(dashboard.snapshot(at: time + 0.25).cvtGear == nil)
        }
    }

    @Test func cvtGearCodesPreserveBothNibblesUntilTheTransmissionFrameExpires() throws {
        var dashboard = try ForesterCANDashboard(profile: .foresterSJ())
        let upshift = frame(0x148, [0x0B, 0, 0, 0, 0, 0, 0x45, 0])
        let first = dashboard.ingest(upshift, at: 1)
        #expect(first.selectorCode == 5)
        #expect(first.cvtGear2Code == 4)

        let downshift = frame(0x148, [0x0B, 0, 0, 0, 0, 0, 0x54, 0])
        let second = dashboard.ingest(downshift, at: 1.125)
        #expect(second.selectorCode == 4)
        #expect(second.cvtGear2Code == 5)

        let outOfDrive = frame(0x148, [0x0E, 0, 0, 0, 0, 0, 0x0F, 0])
        let parked = dashboard.ingest(outOfDrive, at: 1.25)
        #expect(parked.selectorCode == 15)
        #expect(parked.cvtGear2Code == 0)
        let short = frame(0x148, Array(upshift.payload.dropLast()))
        let extended = frame(0x148, upshift.payload, extended: true)
        #expect(dashboard.ingest(short, at: 1.5) == ForesterThermalReadings())
        #expect(dashboard.ingest(extended, at: 1.5) == ForesterThermalReadings())
        #expect(dashboard.snapshot(at: 1.75) == parked)
        #expect(dashboard.snapshot(at: 1.751).cvtGear2Code == nil)
    }

    @Test func replayAllowsNormalSlowFrameGapsWithoutExtendingFastGaugeLifetime() throws {
        let text = """
        (1.0) can0 374#0000000100000000
        (1.0) can0 6D1#0000000000000000
        (1.0) can0 140#0000000000000000
        """
        let recording = try CANLogImporter.read(data: Data(text.utf8), profile: .foresterSJ())
        func value(_ id: UInt32, _ name: String, at time: Double) throws -> Double? {
            let series = try #require(recording.series.first { $0.messageID == id && $0.signal.name == name })
            let maximumAge = ForesterCANDashboard.maximumAge(for: series.messageID, isExtended: series.isExtended)
            return series.snapshot(at: time)?.gaugeValue(maximumAge: maximumAge)
        }
        #expect(try value(0x374, "DOOR_OPEN_FR", at: 0.999) == 1)
        #expect(try value(0x374, "DOOR_OPEN_FR", at: 2.001) == nil)
        #expect(try value(0x6D1, "Units", at: 1.2) == 0)
        #expect(try value(0x6D1, "Units", at: 2.401) == nil)
        #expect(try value(0x140, "Engine_RPM", at: 0.5) == 0)
        #expect(try value(0x140, "Engine_RPM", at: 0.501) == nil)
        #expect(ForesterCANDashboard.maximumAge(for: 0x374, isExtended: true) == 0.5)
    }

    @Test func unavailableEngineTemperaturesImmediatelyClearOnlyTheirField() throws {
        var dashboard = try ForesterCANDashboard(profile: .foresterSJ2017Thermal())
        dashboard.ingest(frame(0x360, [0, 0, 90, 120, 0, 0, 8, 0]), at: 0)
        dashboard.ingest(frame(0x360, [0, 0, 0xff, 20, 0, 0, 0, 0]), at: 0.1)
        #expect(dashboard.snapshot(at: 0.1).oilC == nil)
        #expect(dashboard.snapshot(at: 0.1).coolantC == -20)
        #expect(dashboard.snapshot(at: 0.1).coldShiftRequest == false)
        dashboard.ingest(frame(0x360, [0, 0, 0, 0xff, 0, 0, 8, 0]), at: 0.2)
        #expect(dashboard.snapshot(at: 0.2).oilC == -40)
        #expect(dashboard.snapshot(at: 0.2).coolantC == nil)
    }

    @Test func invalidFramesCannotRefreshThermalGauges() throws {
        var dashboard = try ForesterCANDashboard(profile: .foresterSJ2017Thermal())
        dashboard.ingest(frame(0x368, [0, 0x40, 0, 100, 0, 0, 0, 0]), at: 0)
        let short = frame(0x368, [0, 0, 0, 170, 0, 0, 0])
        let extended = frame(0x368, [0, 0, 0, 170, 0, 0, 0, 0], extended: true)
        #expect(dashboard.ingest(short, at: 0.4) == ForesterThermalReadings())
        #expect(dashboard.ingest(extended, at: 0.5) == ForesterThermalReadings())
        #expect(dashboard.snapshot(at: 0.5).cvtfC == 50)
        #expect(dashboard.snapshot(at: 0.51).cvtfC == nil)
        #expect(dashboard.snapshot(at: 0.51).atOilTempCommand == nil)
    }

    @Test func replayUsesExactStatusCodeAndPreservesItsBitsAtConstantTemperature() throws {
        let text = """
        (4.0) can0 368#003F008200000000
        (4.1) can0 368#007F008200000000
        (4.2) can0 368#00BF008200000000
        (4.3) can0 368#00FF008200000000
        (4.4) can0 149#0000FF0000000000
        (4.5) can0 360#0000FF0100000800
        (4.6) can0 360#000002FF00000000
        (4.7) can0 00000368#0040008200000000
        (4.8) can0 368#00400082
        """
        let recording = try CANLogImporter.read(data: Data(text.utf8), profile: .foresterSJ2017Thermal())
        func points(_ name: String) throws -> [CANObservation] {
            try #require(recording.series.first(where: { $0.signal.name == name })).points
        }
        #expect(try points("CVTF_Temp").map(\.value) == [80, 80, 80, 80])
        let commands = try points("AT_OIL_TEMP_Command")
        #expect(commands.map(\.value) == [0, 1, 0, 0])
        #expect(commands.map(\.rawBits) == [0, 1, 2, 3])
        #expect(try points("Cold_Shift_Request").map(\.value) == [1, 0])
        #expect(try points("TCM_Requested_RPM").map(\.value) == [2_040])
        #expect(try points("Oil_Temp").map(\.value) == [-38])
        #expect(try points("Coolant_Temp").map(\.value) == [-39])
        #expect(recording.statistics.unknownIDFrames == 1)
        #expect(recording.statistics.dlcMismatchFrames == 1)
    }
}
