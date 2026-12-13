public enum ForesterWheel: String, CaseIterable, Sendable {
    case frontLeft = "FL"
    case frontRight = "FR"
    case rearLeft = "RL"
    case rearRight = "RR"
}

/// A value is present only if its source supplied a usable measurement.
public struct ForesterThermalReadings: Equatable, Sendable {
    public var rpm: Double?
    public var speedKPH: Double?
    public var wheelSpeedKPH: [ForesterWheel: Double] = [:]
    public var oilC: Double?
    public var coolantC: Double?
    public var cvtfC: Double?
    public var requestedRPM: Double?
    public var atOilTempCommand: Bool?
    public var coldShiftRequest: Bool?
    public var parkingLightSwitch: Bool?
    public var headlightSwitch: Bool?
    public var steeringAngleDegrees: Double?
    public var brakeLightFlag: Bool?
    public var brakePedalFlag: Bool?
    /// The raw code of the upstream Gear field, also used for the selector labels.
    public var selectorCode: UInt8?
    /// The forward gear code observed in Drive on the Forester SJ.
    public var cvtGear: UInt8?
    /// The separate raw code of the upstream Gear_2 field.
    public var cvtGear2Code: UInt8?
    public var leftBlinkerFlag: Bool?
    public var rightBlinkerFlag: Bool?

    public init() {}
}

public struct ForesterCANDashboard: Sendable {
    public static let engineID: UInt32 = 0x140
    public static let wheelsID: UInt32 = 0x0D4
    static let requestedRPMID: UInt32 = 0x149
    static let lightingSwitchID: UInt32 = 0x152
    static let engineTempID: UInt32 = 0x360
    static let transmissionTempID: UInt32 = 0x368
    public static let steeringID: UInt32 = 0x002
    public static let brakeFlagsID: UInt32 = 0x0D3
    public static let selectorID: UInt32 = 0x148
    public static let blinkerFlagsID: UInt32 = 0x282
    public static let thermalMessageIDs = [engineID, wheelsID, requestedRPMID, engineTempID, transmissionTempID]

    public static let broadcastMessageIDs = thermalMessageIDs
        + [lightingSwitchID, steeringID, brakeFlagsID, selectorID, blinkerFlagsID]

    /// Default expiry for the fast broadcasts and frames without a known cadence.
    public static let maximumAge: Double = 0.5

    /// Allow two nominal periods for known slow standard frames from this Forester profile.
    public static func maximumAge(for messageID: UInt32, isExtended: Bool = false) -> Double {
        guard !isExtended else { return maximumAge }
        switch messageID {
        case 0x374: return 2.0 // BodyInfo: nominal 1 s
        case 0x6D1: return 2.4 // Dash_State: nominal 1.2 s
        default: return maximumAge
        }
    }

    private static let selectorLabels = (try? CANProfile.upstreamForesterSJ())?.messages
        .first(where: { $0.id == selectorID && !$0.isExtended })?.signals
        .first(where: { $0.name == "Gear" })?.valueDescriptions ?? [:]

    public static func selectorLabel(for code: UInt8) -> String? {
        selectorLabels[String(code)]
    }

    private let decoder: CANDecoder
    private let useThermalProfile: Bool
    private var latest: [UInt32: (values: ForesterThermalReadings, time: Double)] = [:]

    public init(profile: CANProfile) throws {
        decoder = try CANDecoder(profile: profile)
        useThermalProfile = [CANProfile.foresterID, CANProfile.foresterThermalID].contains(profile.id)
    }

    /// Returns just the observations in this frame, suitable for a sparse recording.
    /// Use monotonic host reception time for live frames.
    @discardableResult
    public mutating func ingest(_ frame: CANFrame, at time: Double) -> ForesterThermalReadings {
        var sample = ForesterThermalReadings()
        guard time.isFinite, !frame.isExtended, Self.broadcastMessageIDs.contains(frame.messageID),
              useThermalProfile || [Self.engineID, Self.wheelsID, Self.lightingSwitchID].contains(frame.messageID),
              case .decoded(_, let signals) = decoder.decode(frame) else { return sample }

        func value(_ name: String) -> Double? {
            guard let signal = signals.first(where: { $0.definition.name == name }), !signal.isOutsideDeclaredRange else { return nil }
            return signal.value
        }
        switch frame.messageID {
        case Self.engineID:
            guard let rpm = value("Engine_RPM") else { return sample }
            sample.rpm = rpm
        case Self.wheelsID:
            for wheel in ForesterWheel.allCases {
                sample.wheelSpeedKPH[wheel] = value(wheel.rawValue)
            }
            let speeds = ForesterWheel.allCases.compactMap { sample.wheelSpeedKPH[$0] }
            if speeds.count == ForesterWheel.allCases.count {
                sample.speedKPH = speeds.reduce(0, +) / Double(speeds.count)
            }
        case Self.requestedRPMID:
            sample.requestedRPM = value("TCM_Requested_RPM")
        case Self.lightingSwitchID:
            sample.parkingLightSwitch = value("Runlights").map { $0 == 1 }
            sample.headlightSwitch = value("Headlights").map { $0 == 1 }
        case Self.steeringID:
            sample.steeringAngleDegrees = value("Steering_Angle")
        case Self.brakeFlagsID:
            sample.brakeLightFlag = value("Brake_Light").map { $0 == 1 }
            sample.brakePedalFlag = value("Brake_Pedal_On").map { $0 == 1 }
        case Self.selectorID:
            sample.selectorCode = value("Gear").flatMap { UInt8(exactly: $0) }
            // The low nibble of byte 0 is 0xB in the observed Drive frames.
            if let code = sample.selectorCode, (1...6).contains(code),
               let selector = frame.payload.first, selector & 0x0F == 0x0B {
                sample.cvtGear = code
            }
            sample.cvtGear2Code = value("Gear_2").flatMap { UInt8(exactly: $0) }
        case Self.blinkerFlagsID:
            sample.leftBlinkerFlag = value("LEFT_BLINKER").map { $0 == 1 }
            sample.rightBlinkerFlag = value("RIGHT_BLINKER").map { $0 == 1 }
        case Self.engineTempID:
            sample.oilC = value("Oil_Temp")
            sample.coolantC = value("Coolant_Temp")
            sample.coldShiftRequest = value("Cold_Shift_Request").map { $0 == 1 }
        case Self.transmissionTempID:
            sample.cvtfC = value("CVTF_Temp")
            sample.atOilTempCommand = value("AT_OIL_TEMP_Command").map { $0 == 1 }
        default:
            return sample
        }
        latest[frame.messageID] = (sample, time)
        return sample
    }

    public func snapshot(at time: Double) -> ForesterThermalReadings {
        func fresh(_ id: UInt32) -> ForesterThermalReadings? {
            guard let entry = latest[id], (0...Self.maximumAge(for: id)).contains(time - entry.time) else { return nil }
            return entry.values
        }
        var result = ForesterThermalReadings()
        result.rpm = fresh(Self.engineID)?.rpm
        if let wheels = fresh(Self.wheelsID) {
            result.speedKPH = wheels.speedKPH
            result.wheelSpeedKPH = wheels.wheelSpeedKPH
        }
        result.requestedRPM = fresh(Self.requestedRPMID)?.requestedRPM
        let switches = fresh(Self.lightingSwitchID)
        result.parkingLightSwitch = switches?.parkingLightSwitch
        result.headlightSwitch = switches?.headlightSwitch
        result.steeringAngleDegrees = fresh(Self.steeringID)?.steeringAngleDegrees
        let brakeFlags = fresh(Self.brakeFlagsID)
        result.brakeLightFlag = brakeFlags?.brakeLightFlag
        result.brakePedalFlag = brakeFlags?.brakePedalFlag
        let transmissionState = fresh(Self.selectorID)
        result.selectorCode = transmissionState?.selectorCode
        result.cvtGear = transmissionState?.cvtGear
        result.cvtGear2Code = transmissionState?.cvtGear2Code
        let blinkerFlags = fresh(Self.blinkerFlagsID)
        result.leftBlinkerFlag = blinkerFlags?.leftBlinkerFlag
        result.rightBlinkerFlag = blinkerFlags?.rightBlinkerFlag
        let engine = fresh(Self.engineTempID)
        result.oilC = engine?.oilC
        result.coolantC = engine?.coolantC
        result.coldShiftRequest = engine?.coldShiftRequest
        let transmission = fresh(Self.transmissionTempID)
        result.cvtfC = transmission?.cvtfC
        result.atOilTempCommand = transmission?.atOilTempCommand
        return result
    }

    public func readings(at time: Double) -> (rpm: Double?, speedKPH: Double?) {
        let readings = snapshot(at: time)
        return (readings.rpm, readings.speedKPH)
    }
}
