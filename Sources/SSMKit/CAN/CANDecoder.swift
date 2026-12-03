import Foundation

public struct CANFrame: Sendable, Equatable, Codable {
    public let interface: String
    public let messageID: UInt32
    public let isExtended: Bool
    public let payload: [UInt8]
    /// Adapter capture time mapped onto the host monotonic clock for a live passive session.
    public let receivedUptime: TimeInterval?

    public init(interface: String, messageID: UInt32, isExtended: Bool = false, payload: [UInt8],
                receivedUptime: TimeInterval? = nil) {
        self.interface = interface; self.messageID = messageID; self.isExtended = isExtended; self.payload = payload
        self.receivedUptime = receivedUptime
    }
}

public struct CANDecodedSignal: Sendable, Equatable {
    public let definition: CANSignalDefinition
    /// The exact raw bit pattern is retained even when Double cannot represent a 64-bit integer exactly.
    public let rawBits: UInt64
    public let rawValue: Double
    public let value: Double
    public let enumLabel: String?
    public let isOutsideDeclaredRange: Bool
}

public enum CANDecodeResult: Sendable, Equatable {
    case unknownMessage
    case lengthMismatch(expected: Int, actual: Int)
    case decoded(message: CANMessageDefinition, signals: [CANDecodedSignal])
}

/// Decode only. No CAN transmission, ECU address selection, checksum claims or guessed units.
public struct CANDecoder: Sendable {
    private let messages: [UInt64: CANMessageDefinition]

    public init(profile: CANProfile) throws {
        try profile.validate()
        messages = Dictionary(uniqueKeysWithValues: profile.messages.map {
            (Self.key($0.id, extended: $0.isExtended), $0)
        })
    }

    private static func key(_ id: UInt32, extended: Bool) -> UInt64 {
        UInt64(id) | (extended ? (UInt64(1) << 32) : 0)
    }

    public func definition(for frame: CANFrame) -> CANMessageDefinition? {
        messages[Self.key(frame.messageID, extended: frame.isExtended)]
    }

    public func decode(_ frame: CANFrame) -> CANDecodeResult {
        guard let message = definition(for: frame) else { return .unknownMessage }
        guard message.acceptsDLC(frame.payload.count) else {
            return .lengthMismatch(expected: message.dlc, actual: frame.payload.count)
        }
        let signals = message.signals.compactMap { signal -> CANDecodedSignal? in
            var raw: UInt64 = 0
            for (index, bit) in signal.occupiedBits.enumerated() {
                let value = UInt64((frame.payload[bit / 8] >> (bit % 8)) & 1)
                if signal.byteOrder == .littleEndian { raw |= value << index }
                else { raw = (raw << 1) | value }
            }
            guard raw != signal.unavailableRawValue else { return nil }
            let rawValue: Double
            let enumKey: String
            if signal.isSigned {
                let signed: Int64
                if signal.bitLength == 64 { signed = Int64(bitPattern: raw) }
                else if raw & (UInt64(1) << (signal.bitLength - 1)) != 0 {
                    signed = Int64(bitPattern: raw | (~UInt64(0) << signal.bitLength))
                } else { signed = Int64(raw) }
                rawValue = Double(signed); enumKey = String(signed)
            } else { rawValue = Double(raw); enumKey = String(raw) }
            let value = signal.trueWhenRawEquals.map { raw == $0 ? 1.0 : 0.0 } ?? (rawValue * signal.factor + signal.offset)
            return CANDecodedSignal(definition: signal, rawBits: raw, rawValue: rawValue,
                                    value: value, enumLabel: signal.valueDescriptions[enumKey],
                                    isOutsideDeclaredRange: signal.outsideDeclaredRange(value))
        }
        return .decoded(message: message, signals: signals)
    }
}
