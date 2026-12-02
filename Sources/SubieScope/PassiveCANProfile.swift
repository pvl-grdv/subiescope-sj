import Foundation
import SSMKit

typealias PassiveCANProfile = OpenPortVehicleProfile

extension OpenPortVehicleProfile {
    var channels: [PassiveCANChannel] { self == .foresterSJ ? PassiveCANChannel.allCases : [] }
}

/// Broadcast signals get their own identities. Diagnostic polling never uses these IDs.
enum PassiveCANChannel: String, CaseIterable, Sendable {
    case cvtf, oil, coolant, rpm, requestedRPM, speed, atOilTempCommand, coldShiftRequest

    case parkingLightSwitch, headlightSwitch
    case frontLeftWheelSpeed, frontRightWheelSpeed, rearLeftWheelSpeed, rearRightWheelSpeed

    // Original field order used by unmarked passive-only CSVs and the initial dashboard.
    static let originalThermalLayout: [Self] = [.cvtf, .oil, .coolant, .rpm, .requestedRPM, .speed,
                                                .atOilTempCommand, .coldShiftRequest]

    static func recordedChannel(for series: CANSignalSeries) -> Self? {
        guard !series.isExtended else { return nil }
        switch (series.messageID, series.signal.name) {
        case (ForesterCANDashboard.engineID, "Engine_RPM"): return .rpm
        case (0x149, "TCM_Requested_RPM"): return .requestedRPM
        case (0x360, "Oil_Temp"): return .oil
        case (0x360, "Coolant_Temp"): return .coolant
        case (0x360, "Cold_Shift_Request"): return .coldShiftRequest
        case (0x368, "CVTF_Temp"): return .cvtf
        case (0x368, "AT_OIL_TEMP_Command"): return .atOilTempCommand
        case (0x152, "Runlights"): return .parkingLightSwitch
        case (0x152, "Headlights"): return .headlightSwitch
        case (ForesterCANDashboard.wheelsID, "FL"): return .frontLeftWheelSpeed
        case (ForesterCANDashboard.wheelsID, "FR"): return .frontRightWheelSpeed
        case (ForesterCANDashboard.wheelsID, "RL"): return .rearLeftWheelSpeed
        case (ForesterCANDashboard.wheelsID, "RR"): return .rearRightWheelSpeed
        default: return nil
        }
    }

    var id: String { "can.forester." + rawValue }

    var title: String {
        switch self {
        case .cvtf: return "CVT Fluid Temperature"
        case .oil: return "Engine Oil Temperature"
        case .coolant: return "Coolant Temperature"
        case .rpm: return "Measured Engine RPM"
        case .requestedRPM: return "TCM Requested Engine RPM"
        case .speed: return "Road Speed (Wheel Mean)"
        case .atOilTempCommand: return "AT OIL TEMP Lamp Command"
        case .coldShiftRequest: return "Cold Shift Request"
        case .parkingLightSwitch: return "Parking Light Switch"
        case .headlightSwitch: return "Headlight Switch"
        case .frontLeftWheelSpeed: return "Front Left Wheel Speed"
        case .frontRightWheelSpeed: return "Front Right Wheel Speed"
        case .rearLeftWheelSpeed: return "Rear Left Wheel Speed"
        case .rearRightWheelSpeed: return "Rear Right Wheel Speed"
        }
    }

    var isSwitch: Bool {
        switch self {
        case .atOilTempCommand, .coldShiftRequest, .parkingLightSwitch, .headlightSwitch: return true
        default: return false
        }
    }

    var parameter: ParameterDefinition {
        let conversions: [Conversion]
        switch self {
        case .cvtf, .oil, .coolant:
            conversions = [.init(units: "°C", expression: "x", format: "0", gaugeMin: -40, gaugeMax: 160),
                           .init(units: "°F", expression: "x*1.8+32", format: "0", gaugeMin: -40, gaugeMax: 320)]
        case .rpm, .requestedRPM:
            conversions = [.init(units: "rpm", expression: "x", format: "0", gaugeMin: 0, gaugeMax: 8000)]
        case .speed, .frontLeftWheelSpeed, .frontRightWheelSpeed, .rearLeftWheelSpeed, .rearRightWheelSpeed:
            conversions = [.init(units: "km/h", expression: "x", format: "0.0", gaugeMin: 0, gaugeMax: 200),
                           .init(units: "mph", expression: "x*0.621371", format: "0.0", gaugeMin: 0, gaugeMax: 125)]
        case .atOilTempCommand, .coldShiftRequest, .parkingLightSwitch, .headlightSwitch:
            conversions = [.init(units: "0/1", expression: "x", format: "0", gaugeMin: 0, gaugeMax: 1)]
        }
        return ParameterDefinition(id: id, name: title, kind: isSwitch ? .switchBit : .external, conversions: conversions)
    }

    func value(in readings: ForesterThermalReadings, units: String? = nil) -> Double? {
        let value: Double?
        switch self {
        case .cvtf: value = readings.cvtfC
        case .oil: value = readings.oilC
        case .coolant: value = readings.coolantC
        case .rpm: value = readings.rpm
        case .requestedRPM: value = readings.requestedRPM
        case .speed: value = readings.speedKPH
        case .atOilTempCommand: value = readings.atOilTempCommand.map { $0 ? 1 : 0 }
        case .coldShiftRequest: value = readings.coldShiftRequest.map { $0 ? 1 : 0 }
        case .parkingLightSwitch: value = readings.parkingLightSwitch.map { $0 ? 1 : 0 }
        case .headlightSwitch: value = readings.headlightSwitch.map { $0 ? 1 : 0 }
        case .frontLeftWheelSpeed: value = readings.wheelSpeedKPH[.frontLeft]
        case .frontRightWheelSpeed: value = readings.wheelSpeedKPH[.frontRight]
        case .rearLeftWheelSpeed: value = readings.wheelSpeedKPH[.rearLeft]
        case .rearRightWheelSpeed: value = readings.wheelSpeedKPH[.rearRight]
        }
        switch units {
        case "°F": return value.map { $0 * 1.8 + 32 }
        case "mph": return value.map { $0 * 0.621371 }
        default: return value
        }
    }

    /// Source-qualified because a factory diagnostic can share the broadcast signal's name and units.
    var observationColumn: CSVLogWriter.Column {
        var column = logColumn
        column.title = "CAN · " + column.title
        return column
    }

    /// Also the header stored in legacy passive-only trip files.
    var logColumn: CSVLogWriter.Column {
        var conversion = parameter.conversions[0]
        if conversion.units == "km/h" || conversion.units == "rpm" { conversion.format = "0.000" }
        return .init(id: id, title: title, conversion: conversion)
    }
}
