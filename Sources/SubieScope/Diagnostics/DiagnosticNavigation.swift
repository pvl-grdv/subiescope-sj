#if os(macOS)
import Foundation

/// The place shown in the single main window. Vehicle sessions and running operations
/// have a separate lifetime; none of their state is part of this bookmark.
struct DiagnosticNavigation: Codable, Equatable {
    struct CatalogBlock: Codable, Equatable {
        let source: URL
        let profile: [String]
        let ecuID: String
        let componentID: String?
    }

    struct Procedure: Codable, Equatable {
        let id: String
        let block: CatalogBlock
        let filterToBlock: Bool
    }

    var section: String?
    var checksPage: String?
    var guidedRecipe: String?
    var procedure: Procedure?
    var blocksPage: String?
    var catalogBlock: CatalogBlock?
    var codeReference = false
    var codeBlock: CatalogBlock?
    // Older bookmarks stored only the ECU ID of the trouble code filter.
    var codeFilter: String?
    var showingSnapshots = false
    var previewSnapshot: UUID?
    var openedSnapshot: UUID?

    private static let key = "diagnosticNavigation.v1"

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key),
              var location = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        if let legacyID = location.codeFilter {
            if location.codeBlock == nil, let block = location.catalogBlock, block.ecuID == legacyID {
                location.codeBlock = block
            }
            location.codeFilter = nil
            location.save(to: defaults)
        }
        return location
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.key)
        }
    }
}
#endif
