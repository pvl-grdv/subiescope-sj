import Foundation
import SSMKit

typealias PassiveCANProfile = OpenPortVehicleProfile

extension OpenPortVehicleProfile {
    var channels: [PassiveCANChannel] { self == .foresterSJ ? PassiveCANChannel.allCases : [] }
}

/// Broadcast signals get their own identities. Diagnostic polling never uses these IDs.
enum PassiveCANChannel: String, CaseIterable, Sendable {
    case cvtf, oil, coolant, rpm, requestedRPM, speed, atOilTempCommand, coldShiftRequest, cvtGear

    case parkingLightSwitch, headlightSwitch
    case frontLeftWheelSpeed, frontRightWheelSpeed, rearLeftWheelSpeed, rearRightWheelSpeed
    case steeringAngle, brakeLightFlag, brakePedalFlag, selectorPosition, leftBlinkerFlag, rightBlinkerFlag
    case cvtGearCode, cvtGear2Code

    // Original field order used by unmarked passive-only CSVs and default logging.
    static let originalThermalLayout: [Self] = [.cvtf, .oil, .coolant, .rpm, .requestedRPM, .speed,
                                                .atOilTempCommand, .coldShiftRequest]

    static func recordedChannel(for series: CANSignalSeries) -> Self? {
        guard !series.isExtended else { return nil }
        switch (series.messageID, series.signal.name) {
        case (ForesterCANDashboard.steeringID, "Steering_Angle"): return .steeringAngle
        case (ForesterCANDashboard.brakeFlagsID, "Brake_Light"): return .brakeLightFlag
        case (ForesterCANDashboard.brakeFlagsID, "Brake_Pedal_On"): return .brakePedalFlag
        case (ForesterCANDashboard.selectorID, "Gear"): return .selectorPosition
        case (ForesterCANDashboard.selectorID, "Gear_2"): return .cvtGear2Code
        case (ForesterCANDashboard.blinkerFlagsID, "LEFT_BLINKER"): return .leftBlinkerFlag
        case (ForesterCANDashboard.blinkerFlagsID, "RIGHT_BLINKER"): return .rightBlinkerFlag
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
        case .cvtGear: return "CVT Gear"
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
        case .steeringAngle: return "Steering Angle"
        case .brakeLightFlag: return "Brake Light Flag"
        case .brakePedalFlag: return "Brake Pedal Flag"
        case .selectorPosition: return "Selector Position"
        case .leftBlinkerFlag: return "Left Blinker Flag"
        case .rightBlinkerFlag: return "Right Blinker Flag"
        case .cvtGearCode: return "CVT Gear Code"
        case .cvtGear2Code: return "CVT Gear 2 Code"
        }
    }

    var isSwitch: Bool {
        switch self {
        case .atOilTempCommand, .coldShiftRequest, .parkingLightSwitch, .headlightSwitch,
             .brakeLightFlag, .brakePedalFlag, .leftBlinkerFlag, .rightBlinkerFlag: return true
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
        case .steeringAngle:
            conversions = [.init(units: "°", expression: "x", format: "0.0", gaugeMin: -500, gaugeMax: 500)]
        case .selectorPosition, .cvtGear:
            conversions = [.init(units: "code", expression: "x", format: "0")]
        case .cvtGearCode, .cvtGear2Code:
            conversions = [.init(units: "code", expression: "x", format: "0", gaugeMin: 0, gaugeMax: 15)]
        case .atOilTempCommand, .coldShiftRequest, .parkingLightSwitch, .headlightSwitch,
             .brakeLightFlag, .brakePedalFlag, .leftBlinkerFlag, .rightBlinkerFlag:
            conversions = [.init(units: "0/1", expression: "x", format: "0", gaugeMin: 0, gaugeMax: 1)]
        }
        let description: String
        switch self {
        case .selectorPosition: description = "Reported transmission Gear field. CSV stores the raw code."
        case .cvtGear: description = "Virtual gear code (1–6) from the transmission CAN broadcast in Drive."
        case .cvtGearCode: description = "Raw Gear field in transmission CAN frame 0x148."
        case .cvtGear2Code: description = "Raw Gear_2 field in transmission CAN frame 0x148."
        default: description = ""
        }
        return ParameterDefinition(id: id, name: title, description: description,
                                   kind: isSwitch ? .switchBit : .external, conversions: conversions)
    }

    func value(in readings: ForesterThermalReadings, units: String? = nil) -> Double? {
        let value: Double?
        switch self {
        case .cvtf: value = readings.cvtfC
        case .cvtGear: value = readings.cvtGear.map(Double.init)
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
        case .steeringAngle: value = readings.steeringAngleDegrees
        case .brakeLightFlag: value = readings.brakeLightFlag.map { $0 ? 1 : 0 }
        case .brakePedalFlag: value = readings.brakePedalFlag.map { $0 ? 1 : 0 }
        case .selectorPosition, .cvtGearCode: value = readings.selectorCode.map(Double.init)
        case .cvtGear2Code: value = readings.cvtGear2Code.map(Double.init)
        case .leftBlinkerFlag: value = readings.leftBlinkerFlag.map { $0 ? 1 : 0 }
        case .rightBlinkerFlag: value = readings.rightBlinkerFlag.map { $0 ? 1 : 0 }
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

/// A recorded field can have both a labeled selector gauge and a raw code gauge.
struct CANRecordedGauge: Identifiable {
    let series: CANSignalSeries
    let channel: PassiveCANChannel?

    static func options(for series: CANSignalSeries) -> [Self] {
        let channel = PassiveCANChannel.recordedChannel(for: series)
        let gauge = Self(series: series, channel: channel)
        guard channel == .selectorPosition else { return [gauge] }
        return [gauge, Self(series: series, channel: .cvtGearCode)]
    }

    var id: String {
        if channel == .cvtGearCode { return series.id + ":" + PassiveCANChannel.cvtGearCode.id }
        return series.id
    }

    var title: String { channel?.title ?? series.signal.name }
    var conversion: Conversion? { channel?.parameter.conversions.first }
    var usesRawCVTCode: Bool { channel == .cvtGearCode || channel == .cvtGear2Code }

    func readout(_ value: Double, enumLabel: String?) -> String? {
        let parameter = channel?.parameter
        if !usesRawCVTCode, let label = enumLabel ?? parameter?.foresterDiscreteReadout(value) { return label }
        return parameter?.conversions.first?.formatted(value)
    }
}

extension ParameterDefinition {
    var hasForesterDiscreteReadout: Bool {
        id == PassiveCANChannel.selectorPosition.id || id == PassiveCANChannel.cvtGear.id
    }

    func foresterDiscreteReadout(_ value: Double) -> String? {
        guard hasForesterDiscreteReadout, let code = UInt8(exactly: value) else { return nil }
        if id == PassiveCANChannel.cvtGear.id { return (1...6).contains(code) ? String(code) : nil }
        return ForesterCANDashboard.selectorLabel(for: code) ?? "Code \(code)"
    }
}
