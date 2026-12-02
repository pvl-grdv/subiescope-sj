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

    public init() {}
}

public struct ForesterCANDashboard: Sendable {
    public static let engineID: UInt32 = 0x140
    public static let wheelsID: UInt32 = 0x0D4
    static let requestedRPMID: UInt32 = 0x149
    static let lightingSwitchID: UInt32 = 0x152
    static let engineTempID: UInt32 = 0x360
    static let transmissionTempID: UInt32 = 0x368
    public static let thermalMessageIDs = [engineID, wheelsID, requestedRPMID, engineTempID, transmissionTempID]

    public static let broadcastMessageIDs = thermalMessageIDs + [lightingSwitchID]

    /// Maximum time in seconds to display a passive reading after its last valid observation.
    public static let maximumAge: Double = 0.5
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
            guard let entry = latest[id], (0...Self.maximumAge).contains(time - entry.time) else { return nil }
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
