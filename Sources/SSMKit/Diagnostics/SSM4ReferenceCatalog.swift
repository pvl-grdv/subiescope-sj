import Foundation

/// Offline diagnostic definitions from the installed Subaru database or a reference JSON.
public struct SSM4ReferenceCatalog: Decodable, Sendable {
    /// Capture the target of a chosen catalog file or directory before storing its identity.
    public static func canonicalSourceURL(_ url: URL) -> URL {
        URL(fileURLWithPath: url.resolvingSymlinksInPath().standardizedFileURL.path)
    }

    public struct ECU: Decodable, Sendable {
        public let id: String
        public let system: String
        public let dtm: [Parameter]
        public let dtc: [TroubleCode]
        public internal(set) var route: SSM4Installation.Route?
        public internal(set) var applicability: [SSM4Installation.Condition]?
        var tableReplacementIDs: [String]?
        public internal(set) var sourceTables: [String: String]?
        var identityPatterns: [SSM4IdentityPattern]?
        var identityNeedsExternalCheck: Bool?
        var importedComponentID: String?
        var importedReplacementIDs: [String]?

        enum CodingKeys: String, CodingKey {
            case id, system, dtm, dtc, route, applicability, sourceTables, identityPatterns, identityNeedsExternalCheck
            case tableReplacementIDs = "replacementIDs"
            case importedComponentID = "component_id"
            case importedReplacementIDs = "replacement_ids"
        }

        public var replacementIDs: [String]? { tableReplacementIDs ?? importedReplacementIDs }

        public var conditions: [SSM4Installation.Condition] { applicability ?? [] }

        /// The component that identifies this catalog variant, including in a reference-only export.
        public var catalogComponentID: String? {
            guard let value = route?.componentID ?? importedComponentID, !value.isEmpty else { return nil }
            return value
        }
    }

    public struct Pattern: Decodable, Sendable {
        public let label: String
        public let attributes: [String: String]
    }

    public struct Parameter: Decodable, Sendable {
        public let channelID: String
        public let pid: String
        public let label: String
        public let unit: String
        public let attributes: [String: String]?
        public internal(set) var conditions: [SSM4Installation.Condition]?
        /// Older JSON exports contain the count of direct CommSupport records without their contents.
        public internal(set) var exportedSupportCheckCount: Int?
        public internal(set) var patterns: [Pattern]?
        public internal(set) var variableScaling: [[String: String]]?

        enum CodingKeys: String, CodingKey {
            case channelID = "channel_id"
            case exportedSupportCheckCount = "support_check_count"
            case pid, label, unit, attributes, conditions, patterns, variableScaling
        }
    }

    public struct TroubleCode: Decodable, Sendable {
        public let code: String
        public let label: String
        public internal(set) var attributes: [String: String]?
        public internal(set) var conditions: [SSM4Installation.Condition]?
    }

    public struct ServiceProcedureReference: Identifiable, Sendable {
        public let id: String
        public let title: String
        public let system: String
        public let ecuID: String
        /// Index of the applicable variant in this catalog instance.
        public let ecuIndex: Int
        public let parameters: [Parameter]
        public let troubleCodes: [TroubleCode]
        public let missingChannelIDs: [String]
        public let missingTroubleCodes: [String]
    }

    public let profile: String
    public let ecus: [ECU]

    private static let foresterProfile = "NA-Forester-17MY"
    private static let cvtECUID = "12022"

    public var serviceProcedures: [ServiceProcedureReference] {
        guard profile == Self.foresterProfile else { return [] }
        let variants = ecus.indices.filter { ecus[$0].id == Self.cvtECUID }
        guard variants.count == 1, let ecuIndex = variants.first else { return [] }
        let transmission = ecus[ecuIndex]

        let channelIDs = ["320"]
        let codes = ["P0711", "P0712", "P0713"]
        let parameters = transmission.dtm.filter { channelIDs.contains($0.channelID) }
        let troubleCodes = transmission.dtc.filter { codes.contains($0.code) }
        let availableChannels = Set(parameters.map(\.channelID))
        let availableCodes = Set(troubleCodes.map(\.code))

        return [
            ServiceProcedureReference(
                id: "cvt-fluid-level-inspection",
                title: "CVT Fluid Level Inspection",
                system: transmission.system,
                ecuID: transmission.id,
                ecuIndex: ecuIndex,
                parameters: parameters,
                troubleCodes: troubleCodes,
                missingChannelIDs: channelIDs.filter { !availableChannels.contains($0) },
                missingTroubleCodes: codes.filter { !availableCodes.contains($0) }
            )
        ]
    }

    enum CodingKeys: String, CodingKey {
        case version = "schema_version"
        case profile, ecus
    }

    init(profile: String, ecus: [ECU]) {
        self.profile = profile
        self.ecus = ecus
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        guard version == 1 else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: container,
                debugDescription: "Unsupported SSM4 catalog schema version \(version).")
        }
        profile = try container.decode(String.self, forKey: .profile)
        ecus = try container.decode([ECU].self, forKey: .ecus)
    }
}

extension SSM4ReferenceCatalog.Pattern {
    private enum CodingKeys: String, CodingKey { case label, attributes }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        label = try container.decode(String.self, forKey: .label)
        if let nested = try container.decodeIfPresent([String: String].self, forKey: .attributes) {
            attributes = nested
        } else {
            var inline = try [String: String](from: decoder)
            inline.removeValue(forKey: "label")
            attributes = inline
        }
    }
}
