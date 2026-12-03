/// Project-derived thermal fields for the North American MY2017 SJ with the FB25 and TR580.
/// The bundled opendbc profile and its upstream attribution are preserved separately.
extension CANProfile {
    static let foresterID = "subiescope.forester-sj"
    static let foresterThermalID = "subiescope.forester-sj-na-2017-fb25-tr580-thermal"

    public static func foresterSJ2017Thermal() throws -> CANProfile {
        try foresterSJ()
    }

    public static func foresterSJ() throws -> CANProfile {
        let base = try upstreamForesterSJ()
        let messages = base.messages.map { message in
            let signals: [CANSignalDefinition]
            switch message.id {
            case 0x0D3, 0x150:
                // The published MY2017 CAN-LOG recordings contain these shorter sizes.
                // The pinned signal definitions all fit without padding or changing offsets.
                let shortDLC = message.id == 0x0D3 ? 7 : 2
                return CANMessageDefinition(id: message.id, name: message.name, dlc: message.dlc,
                    isExtended: message.isExtended, signals: message.signals, shortDLC: shortDLC)
            case ForesterCANDashboard.engineID:
                // The open definition already has the RPM field and scaling.
                signals = message.signals.map { signal in
                    guard signal.name == "Engine_RPM" else { return signal }
                    return CANSignalDefinition(name: signal.name, startBit: signal.startBit, bitLength: signal.bitLength,
                        byteOrder: signal.byteOrder, isSigned: signal.isSigned, factor: signal.factor, offset: signal.offset,
                        minimum: signal.minimum, maximum: signal.maximum, unit: "rpm", valueDescriptions: signal.valueDescriptions)
                }
            case ForesterCANDashboard.requestedRPMID:
                signals = message.signals + [.init(name: "TCM_Requested_RPM", startBit: 16, bitLength: 8,
                    factor: 8, unit: "rpm")]
            case ForesterCANDashboard.engineTempID:
                signals = message.signals.map { signal in
                    guard signal.name == "Oil_Temp" || signal.name == "Coolant_Temp" else { return signal }
                    return CANSignalDefinition(name: signal.name, startBit: signal.startBit, bitLength: signal.bitLength,
                        byteOrder: signal.byteOrder, isSigned: signal.isSigned, factor: signal.factor, offset: signal.offset,
                        minimum: -40, maximum: 214, unit: "°C", unavailableRawValue: 0xff)
                } + [.init(name: "Cold_Shift_Request", startBit: 51, bitLength: 1,
                    valueDescriptions: ["0": "Off", "1": "On"])]
            default:
                return message
            }
            return CANMessageDefinition(id: message.id, name: message.name, dlc: message.dlc,
                isExtended: message.isExtended, signals: signals)
        }
        let transmissionTemps = CANMessageDefinition(id: ForesterCANDashboard.transmissionTempID,
            name: "TCM_Thermal_Status", dlc: 8, signals: [
                .init(name: "CVTF_Temp", startBit: 24, bitLength: 8, offset: -50, unit: "°C"),
                .init(name: "AT_OIL_TEMP_Command", startBit: 14, bitLength: 2, minimum: 0, maximum: 1,
                    valueDescriptions: ["0": "Off", "1": "On", "2": "Off", "3": "Off"], trueWhenRawEquals: 1)
            ])
        let profile = CANProfile(id: foresterID, name: "Forester SJ",
            platform: base.platform, modelYears: base.modelYears,
            verification: "Base definitions come from the 2017–18 SJ opendbc profile. The seven-byte 0x0D3 and two-byte 0x150 lengths were observed in MY2017 recordings. Brake pressure fields have no calibrated units. On a stationary North American MY2017 FB25/TR580, the Stalk Runlights and Headlights fields tracked the parking-light and low-beam selections. Additional engine and transmission definitions are specific to the North American MY2017 FB25/TR580. Their interpretation on other variants is unverified. The broadcasts were observed on a parked vehicle. The cold-shift and AT OIL TEMP indications were identified in stock calibrations; their asserted states have not been observed on the vehicle. CVTF may include a substitute value.",
            provenance: base.provenance + [.foresterThermalOverlay], messages: messages + [transmissionTemps])
        try profile.validate()
        return profile
    }
}
