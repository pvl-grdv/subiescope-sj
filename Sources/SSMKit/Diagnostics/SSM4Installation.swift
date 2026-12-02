import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// An index of decoded Subaru SSM4 installation data. Catalogs are loaded on demand.
public struct SSM4Installation: Sendable {
    public enum LabelLanguage: String, CaseIterable, Sendable {
        case english, russian

        public var title: String {
            switch self {
            case .english: return "English"
            case .russian: return "Русский"
            }
        }
    }

    public struct Profile: Identifiable, Equatable, Sendable {
        public let id: String
        public let region: String
        public let vehicleID: String
        public let publication: String
        public let title: String
        public let ecuCount: Int
        fileprivate let recordIndex: Int
        fileprivate let vinRules: [VINRule]

        /// Identifies a profile across database reloads even when the vehicle records change order.
        public var identityComponents: [String] { [region, vehicleID, publication, title] }

        fileprivate var isForester17MY: Bool {
            region == "NA" && vehicleID == "1602" && publication == "G822_B_" && title.contains("17MY")
        }
    }

    public struct Route: Decodable, Sendable {
        public let componentID: String
        public let parameterID: String?
        public let handler: String?
        public let requestID: UInt32?
        public let responseID: UInt32?
        public let protocolID: UInt32?
        public let bitRate: UInt32?
        public let connectFlags: UInt32?
        public let transmitFlags: UInt32?
        public let additionalAddress: UInt32?

        public var usesAdditionalAddressByte: Bool { (transmitFlags ?? 0) & 0x80 != 0 }
    }

    public struct Condition: Codable, Sendable {
        public let replacementID: String?
        public let attributes: [String: String]
    }

    public enum ImportError: LocalizedError {
        case databaseNotFound
        case invalidTable(String, String)
        case unknownProfile

        public var errorDescription: String? {
            switch self {
            case .databaseNotFound:
                return "Select a decoded SSM4 folder or VehicleSystem.xml alongside its regional tables."
            case .invalidTable(let filename, let reason):
                return "\(filename): \(reason)"
            case .unknownProfile:
                return "This vehicle profile is no longer in the database. Open the installation again."
            }
        }
    }

    public let profiles: [Profile]
    private let databases: [String: URL]

    public var preferredProfile: Profile? {
        profiles.first(where: \.isForester17MY) ?? profiles.first { $0.ecuCount > 0 }
    }

    public init(sourceURL: URL) throws {
        if try sourceURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
            try self.init(directory: sourceURL)
        } else {
            guard sourceURL.lastPathComponent == "VehicleSystem.xml" else { throw ImportError.databaseNotFound }
            try self.init(directory: sourceURL.deletingLastPathComponent())
        }
    }

    public init(directory: URL) throws {
        let locations = Self.findDatabases(in: directory)
        guard !locations.isEmpty else { throw ImportError.databaseNotFound }
        databases = locations
        profiles = try locations.sorted(by: { $0.key < $1.key }).flatMap { region, database in
            let root = try Self.table("VehicleSystem.xml", root: "VehicleSystemTable", in: database)
            return try root.elements(forName: "Vehicle").enumerated().map { index, vehicle in
                guard let id = vehicle.field("Id") else {
                    throw ImportError.invalidTable("VehicleSystem.xml", "a Vehicle record is missing its Id")
                }
                return Profile(
                    id: "\(region)/\(index)", region: region, vehicleID: id,
                    publication: vehicle.field("PubNo") ?? "",
                    title: vehicle.field("Comment") ?? "Vehicle \(id)",
                    ecuCount: vehicle.elements(forName: "System").reduce(0) { $0 + $1.elements(forName: "Ecu").count },
                    recordIndex: index,
                    vinRules: vehicle.elements(forName: "VinCode").compactMap(VINRule.init)
                )
            }
        }
    }

    /// Factory VIN mask candidates. Profiles with unsupported condition types remain available for manual selection.
    public func profiles(matchingVIN input: String) -> [Profile] {
        let vin = Array(input.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().utf8)
        guard vin.count == 17, vin.allSatisfy({
            (48...57).contains($0) || ((65...90).contains($0) && ![73, 79, 81].contains($0))
        }) else { return [] }
        return profiles.filter { profile in
            profile.ecuCount > 0 && profile.vinRules.contains { $0.matches(vin) }
        }
    }

    public func catalog(for profileID: String, language: LabelLanguage = .english) throws -> SSM4ReferenceCatalog {
        guard let profile = profiles.first(where: { $0.id == profileID }),
              let db = databases[profile.region] else { throw ImportError.unknownProfile }
        let source = try Self.table("VehicleSystem.xml", root: "VehicleSystemTable", in: db)
        let vehicles = source.elements(forName: "Vehicle")
        guard vehicles.indices.contains(profile.recordIndex) else { throw ImportError.unknownProfile }
        let vehicle = vehicles[profile.recordIndex]
        guard vehicle.field("Id") == profile.vehicleID,
              (vehicle.field("PubNo") ?? "") == profile.publication,
              (vehicle.field("Comment") ?? "Vehicle \(profile.vehicleID)") == profile.title else {
            throw ImportError.unknownProfile
        }

        func dictionary(_ name: String) throws -> [String: String] {
            let table = try Self.table(name, root: "DiagWordsTable", in: db)
            return Dictionary(table.elements(forName: "CData").compactMap { element -> (String, String)? in
                guard let id = element.field("DicId"), let text = element.stringValue else { return nil }
                return (id, text)
            }, uniquingKeysWith: { first, _ in first })
        }
        let labels = try dictionary("M_English.xml")
        let russian = language == .russian ? (try? dictionary("M_Russian.xml")) ?? [:] : [:]
        let translations = russian.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        func label(_ value: String?) -> String {
            guard let value else { return "" }
            return translations[value] ?? labels[value] ?? value
        }

        let components = try Self.index("Component.xml", root: "ComponentTable", records: "Component", in: db)
        let profiles = try Self.index("Parameter.xml", root: "ParameterTable", records: "Parameter", in: db)
        var dtmTables: [String: [SSM4ReferenceCatalog.Parameter]] = [:]
        var dtcTables: [String: [SSM4ReferenceCatalog.TroubleCode]] = [:]
        typealias IdentityRules = (patterns: [SSM4IdentityPattern], needsExternalCheck: Bool)
        var cachedIdentityRules: [String: IdentityRules] = [:]

        func identityRules(_ file: String?) throws -> IdentityRules {
            guard profile.isForester17MY, let file,
                  file.range(of: "^[0-9]+_API[0-9]*\\.xml$", options: .regularExpression) != nil else { return ([], false) }
            if let cached = cachedIdentityRules[file] { return cached }
            guard FileManager.default.fileExists(atPath: db.appendingPathComponent(file).path) else { return ([], false) }
            let api = try Self.table(file, root: "ApiTable", in: db)
            let connect = api.elements(forName: "Api").first {
                $0.field("Id") == "3" && $0.field("ApiName") == "CMD_Connect_Bvp"
            }
            let rows = connect?.elements(forName: "SsmId") ?? []
            let patterns = rows.compactMap { row -> SSM4IdentityPattern? in
                guard row.field("Sid") == "$22", row.field("Pid") == "$F100",
                      row.field("Condition") == "1", ["1", "2"].contains(row.field("LogicalType")),
                      let mask = Self.identityBytes(row.field("DataMask")),
                      let value = Self.identityBytes(row.field("DataPtn")),
                      mask.count == 3, value.count == 3 else { return nil }
                return .init(mask: mask, value: value)
            }
            // Negative and compound API rules require their own evaluator.
            // Keep these variants as candidates when the rule semantics are incomplete.
            let rules: IdentityRules = (
                patterns.count == rows.count ? patterns : [],
                connect?.elements(forName: "PreExternCommCondition").isEmpty == false
            )
            cachedIdentityRules[file] = rules
            return rules
        }

        func parameters(_ file: String?) throws -> [SSM4ReferenceCatalog.Parameter] {
            guard let file else { return [] }
            if let cached = dtmTables[file] { return cached }
            let table = try Self.definition(file, suffix: "DTM", root: "DataMonitorTable", in: db)
            let rows = try table.elements(forName: "Pid").map { row in
                guard let id = row.field("PidId") else {
                    throw ImportError.invalidTable(file, "a parameter is missing its PidId")
                }
                return SSM4ReferenceCatalog.Parameter(
                    channelID: id, pid: row.field("PidNo") ?? "", label: label(row.field("SignalName")),
                    unit: row.field("Unit").map { labels[$0] ?? $0 } ?? "", attributes: row.fields,
                    conditions: Self.conditions(in: row),
                    patterns: row.elements(forName: "Pattern").map {
                        .init(label: label($0.field("Str")), attributes: $0.fields)
                    },
                    variableScaling: row.elements(forName: "VariableLsb").map(\.fields)
                )
            }
            dtmTables[file] = rows
            return rows
        }

        func troubleCodes(_ file: String?) throws -> [SSM4ReferenceCatalog.TroubleCode] {
            guard let file else { return [] }
            if let cached = dtcTables[file] { return cached }
            let table = try Self.definition(file, suffix: "DTC", root: "DtcTable", in: db)
            let rows = try table.elements(forName: "Dtc").map { row in
                guard let code = row.field("DtcDisp") else {
                    throw ImportError.invalidTable(file, "a trouble code is missing its DtcDisp")
                }
                return SSM4ReferenceCatalog.TroubleCode(
                    code: code, label: label(row.field("DtcName")), attributes: row.fields,
                    conditions: Self.conditions(in: row)
                )
            }
            dtcTables[file] = rows
            return rows
        }

        let ecus = try vehicle.elements(forName: "System").flatMap { system in
            try system.elements(forName: "Ecu").map { ecu in
                guard let id = ecu.field("Id") else {
                    throw ImportError.invalidTable("VehicleSystem.xml", "an ECU is missing its Id")
                }
                let route = ecu.field("ComponentId").map { componentID in
                    let component = components[componentID]
                    let parameterID = component?.field("ParameterId")
                    let settings = parameterID.flatMap { profiles[$0] }
                    return Route(
                        componentID: componentID, parameterID: parameterID, handler: component?.field("CommandDll"),
                        requestID: component?.elements(forName: "EcuAddress").first?.field("Id").flatMap(hexadecimal),
                        responseID: component?.elements(forName: "ToolAddress").first?.field("Id").flatMap(hexadecimal),
                        protocolID: settings?.field("ProtocolId").flatMap(hexadecimal),
                        bitRate: settings?.field("DataRate").flatMap(UInt32.init),
                        connectFlags: settings?.field("ConnectFlag").flatMap(hexadecimal),
                        transmitFlags: settings?.field("TxFlag").flatMap(hexadecimal),
                        additionalAddress: component?.field("N_TA").flatMap(hexadecimal)
                    )
                }
                let paths = ecu.fields.filter { $0.key.hasSuffix("Db") || $0.key.hasSuffix("DbName") }
                let identity = try identityRules(ecu.field("ApiDbName"))
                return try SSM4ReferenceCatalog.ECU(
                    id: id, system: label(system.field("Name")),
                    dtm: parameters(ecu.field("DataMonitorDb")), dtc: troubleCodes(ecu.field("DtcDb")),
                    route: route, applicability: Self.conditions(in: ecu),
                    tableReplacementIDs: ecu.elements(forName: "Replace").compactMap { $0.field("Id") },
                    sourceTables: paths, identityPatterns: identity.patterns, identityNeedsExternalCheck: identity.needsExternalCheck
                )
            }
        }
        let name = profile.isForester17MY ? "NA-Forester-17MY" : "\(profile.region) · \(profile.title)"
        return SSM4ReferenceCatalog(profile: name, ecus: ecus)
    }

    private static func findDatabases(in directory: URL) -> [String: URL] {
        func containsTables(_ url: URL) -> Bool {
            FileManager.default.fileExists(atPath: url.appendingPathComponent("VehicleSystem.xml").path)
        }
        if containsTables(directory) { return [directory.deletingLastPathComponent().lastPathComponent: directory] }
        let regionDatabase = directory.appendingPathComponent("DB", isDirectory: true)
        if containsTables(regionDatabase) { return [directory.lastPathComponent: regionDatabase] }

        for root in [directory, directory.appendingPathComponent("SUBARU", isDirectory: true)] {
            let locations = ["AP", "CSA", "EU", "JP", "ME", "NA"].compactMap { region -> (String, URL)? in
                let db = root.appendingPathComponent("\(region)/DB", isDirectory: true)
                return containsTables(db) ? (region, db) : nil
            }
            if !locations.isEmpty { return Dictionary(uniqueKeysWithValues: locations) }
        }
        return [:]
    }

    private static func table(_ name: String, root: String, in db: URL) throws -> XMLElement {
        let document: XMLDocument
        do {
            let data = try Data(contentsOf: db.appendingPathComponent(name), options: .mappedIfSafe)
            document = try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])
        } catch {
            throw ImportError.invalidTable(name, "could not read decoded XML")
        }
        guard document.dtd == nil, let element = document.rootElement(), element.name == root else {
            throw ImportError.invalidTable(name, "expected a \(root) document")
        }
        return element
    }

    private static func index(_ name: String, root: String, records: String, in db: URL) throws -> [String: XMLElement] {
        let elements = try table(name, root: root, in: db).elements(forName: records)
        return Dictionary(elements.compactMap { element in element.field("Id").map { ($0, element) } },
                          uniquingKeysWith: { first, _ in first })
    }

    private static func identityBytes(_ text: String?) -> [UInt8]? {
        guard let text else { return nil }
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
        var digits = ""
        for part in parts {
            guard part.count == 3, part.first == "$" else { return nil }
            digits.append(contentsOf: part.dropFirst())
        }
        return SSM4IdentificationTarget.hexBytes(digits)
    }

    private static func definition(_ name: String, suffix: String, root: String, in db: URL) throws -> XMLElement {
        guard name.range(of: "^[0-9]+_\(suffix)\\.xml$", options: .regularExpression) != nil else {
            throw ImportError.invalidTable(name, "invalid \(suffix) file reference")
        }
        return try table(name, root: root, in: db)
    }

    private static func conditions(in element: XMLElement) -> [Condition] {
        let direct = element.elements(forName: "CommSupport").map { Condition(replacementID: nil, attributes: $0.fields) }
        let replacements = element.elements(forName: "Replace").flatMap { replacement in
            replacement.elements(forName: "CommSupport").map {
                Condition(replacementID: replacement.field("Id"), attributes: $0.fields)
            }
        }
        return direct + replacements
    }
}

private struct VINRule: Equatable, Sendable {
    private let mask: [UInt8]
    private let pattern: [UInt8]

    init?(_ element: XMLElement) {
        guard element.field("LogicalType") == "2", element.field("Condition") == "1",
              let mask = Self.bytes(element.field("VinMask")),
              let pattern = Self.bytes(element.field("VinPtn")),
              mask.count == pattern.count, (1...17).contains(mask.count),
              mask.contains(where: { $0 != 0 }) else { return nil }
        self.mask = mask
        self.pattern = pattern
    }

    func matches(_ vin: [UInt8]) -> Bool {
        mask.indices.allSatisfy { vin[$0] & mask[$0] == pattern[$0] & mask[$0] }
    }

    private static func bytes(_ string: String?) -> [UInt8]? {
        guard let string else { return nil }
        let parts = string.split(separator: ",", omittingEmptySubsequences: false)
        let values = parts.compactMap { hexadecimal(String($0)).flatMap(UInt8.init(exactly:)) }
        return parts.count == values.count ? values : nil
    }
}

private func hexadecimal(_ string: String) -> UInt32? {
    let value = string.trimmingCharacters(in: .whitespacesAndNewlines)
    guard value.hasPrefix("$") else { return nil }
    return UInt32(value.dropFirst(), radix: 16)
}

private extension XMLElement {
    func field(_ name: String) -> String? { attribute(forName: name)?.stringValue }

    var fields: [String: String] {
        Dictionary((attributes ?? []).compactMap { attribute -> (String, String)? in
            guard let key = attribute.name, let value = attribute.stringValue else { return nil }
            return (key, value)
        }, uniquingKeysWith: { first, _ in first })
    }
}
