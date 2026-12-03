import Foundation

/// Broadcast CAN definitions are independent of diagnostic requests and ECU addresses.
public struct CANSourceProvenance: Codable, Sendable, Equatable {
    public let sourceURL: String
    public let revision: String
    public let license: String
    public let attribution: String
    public let gitBlobSHA: String

    public init(sourceURL: String, revision: String, license: String, attribution: String, gitBlobSHA: String) {
        self.sourceURL = sourceURL; self.revision = revision; self.license = license
        self.attribution = attribution; self.gitBlobSHA = gitBlobSHA
    }

    // Git blob of the project-authored overlay, separate from the upstream DBC source revisions.
    private static let thermalBlob = "4c192ec07cf7970a69d23d2dc7aba9fa2a3d6a3b"
    static let foresterThermalOverlay = CANSourceProvenance(
        sourceURL: ProjectRepository.slug.map { "https://api.github.com/repos/\($0)/git/blobs/\(thermalBlob)" }
            ?? "Sources/SSMKit/CAN/ForesterThermalProfile.swift",
        revision: "thermal-v1", license: "GPL-3.0", attribution: "SubieScope · MY2017 NA FB25/TR580 thermal overlay",
        gitBlobSHA: thermalBlob)
}

public enum CANByteOrder: String, Codable, Sendable {
    case littleEndian, bigEndian
}

public struct CANSignalDefinition: Codable, Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let startBit: Int
    public let bitLength: Int
    public let byteOrder: CANByteOrder
    public let isSigned: Bool
    public let factor: Double
    public let offset: Double
    public let minimum: Double?
    public let maximum: Double?
    /// nil means the source does not specify a unit; it is never inferred from the name.
    public let unit: String?
    public let valueDescriptions: [String: String]
    /// This bit pattern carries no measurement, even when scaling it would yield a plausible number.
    public let unavailableRawValue: UInt64?
    /// A coded status is asserted only for this exact bit pattern. Other patterns decode to zero.
    public let trueWhenRawEquals: UInt64?

    public init(name: String, startBit: Int, bitLength: Int, byteOrder: CANByteOrder = .littleEndian,
                isSigned: Bool = false, factor: Double = 1, offset: Double = 0,
                minimum: Double? = nil, maximum: Double? = nil, unit: String? = nil,
                valueDescriptions: [String: String] = [:], unavailableRawValue: UInt64? = nil,
                trueWhenRawEquals: UInt64? = nil) {
        self.name = name; self.startBit = startBit; self.bitLength = bitLength
        self.byteOrder = byteOrder; self.isSigned = isSigned; self.factor = factor; self.offset = offset
        self.minimum = minimum; self.maximum = maximum; self.unit = unit?.isEmpty == true ? nil : unit
        self.valueDescriptions = valueDescriptions
        self.unavailableRawValue = unavailableRawValue
        self.trueWhenRawEquals = trueWhenRawEquals
    }

    /// DBC Motorola numbering: startBit is the MSB; bit 0 continues at bit 15.
    var occupiedBits: [Int] {
        guard (1...64).contains(bitLength), (0...63).contains(startBit) else { return [] }
        if byteOrder == .littleEndian { return Array(startBit..<(startBit + bitLength)) }
        var bit = startBit
        return (0..<bitLength).map { _ in
            defer { bit = bit % 8 == 0 ? bit + 15 : bit - 1 }
            return bit
        }
    }

    func outsideDeclaredRange(_ value: Double) -> Bool {
        // Several DBCs use [0|0] for unspecified bounds, not a requirement that the value be zero.
        if minimum == 0 && maximum == 0 { return false }
        return minimum.map { value < $0 } == true || maximum.map { value > $0 } == true
    }
}

public struct CANMessageDefinition: Codable, Sendable, Equatable, Identifiable {
    public let id: UInt32
    public let name: String
    public let dlc: Int
    /// An observed shorter layout that carries every field at the same bit position.
    public let shortDLC: Int?
    public let isExtended: Bool
    public let signals: [CANSignalDefinition]

    public init(id: UInt32, name: String, dlc: Int, isExtended: Bool = false,
                signals: [CANSignalDefinition], shortDLC: Int? = nil) {
        self.id = id; self.name = name; self.dlc = dlc; self.isExtended = isExtended; self.signals = signals
        self.shortDLC = shortDLC
    }

    func acceptsDLC(_ count: Int) -> Bool {
        count == dlc || count == shortDLC
    }
}

public struct CANProfile: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let platform: String
    public let modelYears: [Int]
    public let verification: String
    public let provenance: [CANSourceProvenance]
    public let messages: [CANMessageDefinition]

    public init(id: String, name: String, platform: String, modelYears: [Int], verification: String,
                provenance: [CANSourceProvenance] = [], messages: [CANMessageDefinition]) {
        self.id = id; self.name = name; self.platform = platform; self.modelYears = modelYears
        self.verification = verification; self.provenance = provenance; self.messages = messages
    }

    static func upstreamForesterSJ() throws -> CANProfile {
        guard let url = SSMResources.bundle?.url(forResource: "forester-sj-2017-opendbc",
                                                withExtension: "json", subdirectory: "CAN") else {
            throw CANImportError.profileNotFound
        }
        return try load(data: Data(contentsOf: url))
    }

    public static func load(data: Data) throws -> CANProfile {
        let profile = try JSONDecoder().decode(CANProfile.self, from: data)
        try profile.validate()
        return profile
    }

    public func validate() throws {
        guard !id.isEmpty, !messages.isEmpty, messages.count <= 4096 else {
            throw CANImportError.invalidProfile("Missing profile ID or unreasonable message count")
        }
        var keys = Set<String>()
        for message in messages {
            let key = "\(message.isExtended):\(message.id)"
            guard keys.insert(key).inserted, (0...8).contains(message.dlc),
                  message.shortDLC.map({ (0..<message.dlc).contains($0) }) != false,
                  message.id <= (message.isExtended ? 0x1FFFFFFF : 0x7FF),
                  !message.name.isEmpty, message.signals.count <= 256 else {
                throw CANImportError.invalidProfile("Invalid or duplicate CAN message \(message.name)")
            }
            let availableBits = (message.shortDLC ?? message.dlc) * 8
            var names = Set<String>()
            for signal in message.signals {
                let bits = signal.occupiedBits
                guard !signal.name.isEmpty, names.insert(signal.name).inserted,
                      (1...64).contains(signal.bitLength), (0...63).contains(signal.startBit),
                      bits.count == signal.bitLength, bits.allSatisfy({ $0 >= 0 && $0 < availableBits }),
                      signal.factor.isFinite, signal.offset.isFinite,
                      signal.minimum?.isFinite != false, signal.maximum?.isFinite != false else {
                    throw CANImportError.invalidProfile("Invalid signal \(message.name).\(signal.name)")
                }
                if let minimum = signal.minimum, let maximum = signal.maximum, minimum > maximum {
                    throw CANImportError.invalidProfile("Reversed declared range for \(signal.name)")
                }
                let rawMask = UInt64.max >> (64 - signal.bitLength)
                if let unavailable = signal.unavailableRawValue, unavailable > rawMask {
                    throw CANImportError.invalidProfile("Unavailable code exceeds field width for \(signal.name)")
                }
                if let asserted = signal.trueWhenRawEquals,
                   asserted > rawMask || asserted == signal.unavailableRawValue || signal.factor != 1 || signal.offset != 0 {
                    throw CANImportError.invalidProfile("Invalid status encoding for \(signal.name)")
                }
                let magnitude = pow(2.0, Double(signal.bitLength - (signal.isSigned ? 1 : 0)))
                let rawMinimum = signal.isSigned ? -magnitude : 0
                let rawMaximum = magnitude - 1
                guard (rawMinimum * signal.factor + signal.offset).isFinite,
                      (rawMaximum * signal.factor + signal.offset).isFinite else {
                    throw CANImportError.invalidProfile("Scaling overflows for \(signal.name)")
                }
            }
        }
    }
}

public enum CANImportError: Error, LocalizedError, Equatable {
    case profileNotFound
    case invalidProfile(String)
    case invalidLimits
    case unsupportedFileType
    case invalidPosition

    public var errorDescription: String? {
        switch self {
        case .profileNotFound: return "The bundled Forester CAN profile is missing."
        case .invalidProfile(let reason): return "Invalid CAN profile: \(reason)"
        case .invalidLimits: return "CAN import limits must be positive."
        case .unsupportedFileType: return "Choose a regular CAN log file. Directories, devices, pipes and non-file URLs are not supported."
        case .invalidPosition: return "The capture no longer contains this section. Open the file again."
        }
    }
}
