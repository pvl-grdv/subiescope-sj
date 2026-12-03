import Foundation
import SSMKit

enum CatalogCommand {
    private enum Collection: String { case profiles, ecus, parameters, codes, procedures, comparisons }

    private static let help = """
    usage: subiescope-cli catalog profiles|ecus|parameters|codes|procedures|comparisons --source PATH
               [--profile ID] [--ecu ID] [--search TEXT] [--language en|ru] [--json]
      --source    A decoded SSM4 folder, VehicleSystem.xml, or exported catalog JSON.
      --profile   An ID from profiles. XML defaults to the desktop app's preferred profile.
      --ecu       Limit results to a catalog ECU family. Applies to all collections except profiles.
      --language  Label language for XML sources. JSON uses its exported labels.
    Rows describe offline definitions. Vehicle support requires separate identification.
    Comparisons list prepared Forester SJ read sets and passive CAN sources without opening an adapter.
    JSON returns source, selected profile (for ECU queries), and rows. Missing conditions
    mean that the source does not specify them. Empty conditions mean none were declared.
    """

    private struct Options {
        let collection: Collection
        let source: URL
        let profile: String?
        let ecu: String?
        let search: String
        let language: SSM4Installation.LabelLanguage?
        let json: Bool

        init(_ arguments: [String]) {
            var args = arguments[...]
            guard let name = args.popFirst(), let collection = Collection(rawValue: name) else { fail(help) }
            self.collection = collection
            var flags = [String: String]()
            while let flag = args.popFirst() {
                guard flags[flag] == nil else { fail("duplicate catalog option: \(flag)") }
                switch flag {
                case "--json": flags[flag] = ""
                case "--source", "--profile", "--ecu", "--search", "--language":
                    guard let value = args.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
                        fail("\(flag) needs a value")
                    }
                    flags[flag] = value
                default: fail("unknown catalog option: \(flag)\n\(help)")
                }
            }
            guard let path = flags["--source"] else { fail("catalog needs --source PATH") }
            source = URL(fileURLWithPath: path)
            profile = flags["--profile"]
            ecu = flags["--ecu"]
            if ecu != nil && collection == .profiles { fail("--ecu applies to ECU queries") }
            search = (flags["--search"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            json = flags["--json"] != nil
            switch flags["--language"] {
            case "en": language = .english
            case "ru": language = .russian
            case nil: language = nil
            default: fail("--language must be en or ru")
            }
        }

        func matches(_ fields: String...) -> Bool {
            search.isEmpty || fields.contains { $0.localizedCaseInsensitiveContains(search) }
        }

        func matchesPID(_ pid: String) -> Bool {
            guard search.lowercased().hasPrefix("0x") else { return false }
            let digits = search.dropFirst(2)
            return !digits.isEmpty && digits.allSatisfy(\.isHexDigit) &&
                pid.localizedCaseInsensitiveContains(String(digits))
        }
    }

    static func run(_ arguments: [String]) throws {
        if arguments == ["--help"] || arguments == ["help"] { print(help); return }
        let options = Options(arguments)
        let isDirectory = try options.source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        if !isDirectory && options.source.pathExtension.lowercased() == "json" {
            guard options.language == nil else { fail("--language is only available for XML sources") }
            let data = try Data(contentsOf: options.source, options: .mappedIfSafe)
            let catalog: SSM4ReferenceCatalog
            do {
                catalog = try JSONDecoder().decode(SSM4ReferenceCatalog.self, from: data)
            } catch DecodingError.dataCorrupted(let context) {
                fail("invalid catalog JSON: \(context.debugDescription)")
            } catch {
                fail("invalid catalog JSON: \(error.localizedDescription)")
            }
            let row = CatalogProfile(id: catalog.profile, title: catalog.profile, ecuCount: catalog.ecus.count)
            if let requested = options.profile, requested != row.id { fail("unknown catalog profile: \(requested)") }
            if options.collection == .profiles {
                try emit(options.matches(row.id) ? [row] : [], source: "json", options: options)
            } else {
                try query(catalog, profile: row.id, source: "json", options: options)
            }
            return
        }

        let installation = try SSM4Installation(sourceURL: options.source)
        var profiles = installation.profiles
        if let requested = options.profile {
            profiles = profiles.filter { CatalogProfile.identifier($0) == requested }
            guard !profiles.isEmpty else { fail("unknown catalog profile: \(requested)") }
            guard profiles.count == 1 else { fail("ambiguous catalog profile: \(requested)") }
        }
        if options.collection == .profiles {
            let rows = profiles.map(CatalogProfile.init).filter { options.matches($0.id, $0.title) }
            try emit(rows, source: "xml", options: options)
            return
        }
        guard let selected = options.profile == nil ? installation.preferredProfile : profiles.first else {
            fail("no selectable profile in the catalog")
        }
        let catalog = try installation.catalog(for: selected.id, language: options.language ?? .english)
        try query(catalog, profile: CatalogProfile.identifier(selected), source: "xml", options: options)
    }

    private static func query(_ catalog: SSM4ReferenceCatalog, profile: String, source: String,
                              options: Options) throws {
        let ecus = catalog.ecus.filter { options.ecu == nil || $0.id == options.ecu }
        if let requested = options.ecu, ecus.isEmpty { fail("unknown catalog ECU: \(requested)") }
        switch options.collection {
        case .ecus:
            let rows = ecus.filter { options.matches($0.id, $0.system, $0.catalogComponentID ?? "") }.map(CatalogECU.init)
            try emit(rows, source: source, profile: profile, options: options)
        case .parameters:
            let rows = ecus.flatMap { ecu in
                ecu.dtm.filter { options.matches($0.channelID, $0.pid, $0.label, $0.unit) || options.matchesPID($0.pid) }
                    .map { CatalogParameter(ecu: ecu, parameter: $0) }
            }
            try emit(rows, source: source, profile: profile, options: options)
        case .codes:
            let rows = ecus.flatMap { ecu in
                ecu.dtc.filter { options.matches($0.code, $0.label) }.map { CatalogCode(ecu: ecu, code: $0) }
            }
            try emit(rows, source: source, profile: profile, options: options)
        case .procedures:
            let rows = catalog.serviceProcedures.compactMap { reference -> CatalogProcedure? in
                let ecu = catalog.ecus[reference.ecuIndex]
                guard options.ecu == nil || ecu.id == options.ecu,
                      options.matches(reference.id, reference.title, ecu.system) else { return nil }
                return CatalogProcedure(ecu: ecu, reference: reference)
            }
            try emit(rows, source: source, profile: profile, options: options)
        case .comparisons:
            let rows = catalog.foresterSJComparisons.filter { set in
                (options.ecu == nil || options.ecu == set.ecuID) &&
                    options.matches(set.kind.rawValue, set.kind.title, set.ecuID, set.kind.passiveSourceDescription)
            }.map(CatalogCANComparison.init)
            try emit(rows, source: source, profile: profile, options: options)
        case .profiles: break  // Handled before loading XML definitions.
        }
    }

    private struct Output<Row: Encodable>: Encodable {
        let source: String
        let profile: String?
        let rows: [Row]
    }

    private static func emit<Row: CatalogRow>(_ rows: [Row], source: String, profile: String? = nil,
                                              options: Options) throws {
        if options.json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let result = Output(source: source, profile: profile, rows: rows)
            print(String(decoding: try encoder.encode(result), as: UTF8.self))
        } else {
            print("Offline \(source.uppercased()) catalog" + (profile.map { " · \($0)" } ?? ""))
            if rows.isEmpty { print("No matching definitions.") }
            for row in rows { print(row.text) }
        }
    }
}
