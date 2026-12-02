import SSMKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class SSM4ReferenceSource {
    struct Selection: Sendable {
        let id = UUID()
        let url: URL
        let accessURL: URL
        let installation: SSM4Installation?
        let profile: SSM4Installation.Profile?
        let catalog: SSM4ReferenceCatalog

        func bookmark(for ecu: SSM4ReferenceCatalog.ECU) -> DiagnosticNavigation.CatalogBlock {
            .init(source: url,
                  profile: profile?.identityComponents ?? [catalog.profile],
                  ecuID: ecu.id, componentID: ecu.catalogComponentID)
        }

        func index(for block: DiagnosticNavigation.CatalogBlock) -> Int? {
            guard SSM4ReferenceCatalog.canonicalSourceURL(block.source) == url,
                  block.profile == (profile?.identityComponents ?? [catalog.profile]) else { return nil }
            let matches = catalog.ecus.indices.filter { index in
                let ecu = catalog.ecus[index]
                return ecu.id == block.ecuID && (block.componentID == nil || block.componentID == ecu.catalogComponentID)
            }
            return matches.count == 1 ? matches.first : nil
        }
    }

    static let contentTypes: [UTType] = [.folder, .xml, .json]

    private static let bookmarkKey = "ssm4ReferenceBookmark"
    private static let profileKey = "ssm4ReferenceProfile"
    private static let profileSourceKey = "ssm4ReferenceProfileSource"
    private static let languageKey = "ssm4ReferenceLanguage"
    private var didRestore = false
    private(set) var selection: Selection?
    private(set) var isLoading = false
    private(set) var message: String?
    private(set) var language = SSM4Installation.LabelLanguage(
        rawValue: UserDefaults.standard.string(forKey: SSM4ReferenceSource.languageKey) ?? "") ?? .english
    private var hasBookmark = UserDefaults.standard.data(forKey: SSM4ReferenceSource.bookmarkKey)?.isEmpty == false

    var canRemoveSource: Bool { selection != nil || hasBookmark }

    func matchesVIN(_ vin: String?) -> Bool {
        guard let vin, let installation = selection?.installation, let profile = selection?.profile else { return true }
        return installation.profiles(matchingVIN: vin).contains { $0.id == profile.id }
    }

    func restore() async {
        guard !didRestore else { return }
        didRestore = true
        guard let bookmark = UserDefaults.standard.data(forKey: Self.bookmarkKey), !bookmark.isEmpty else {
            return
        }
        do {
            var stale = false
            let url = try (try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                                    relativeTo: nil, bookmarkDataIsStale: &stale))
                ?? URL(resolvingBookmarkData: bookmark, options: [.withoutUI],
                       relativeTo: nil, bookmarkDataIsStale: &stale)
            await open(url, restoringBookmark: true)
        } catch {
            message = "Could not reopen the SSM4 data. Select it again."
        }
    }

    func open(_ url: URL) async {
        await open(url, restoringBookmark: false)
    }

    private func open(_ url: URL, restoringBookmark: Bool) async {
        guard !isLoading else { return }
        didRestore = true
        isLoading = true
        message = nil
        defer { isLoading = false }
        do {
            let defaults = UserDefaults.standard
            let previousSource = restoringBookmark ? defaults.string(forKey: Self.profileSourceKey) : selection?.url.path
            let storedProfile = defaults.stringArray(forKey: Self.profileKey)
            let language = language
            let (selected, bookmark) = try await Task.detached(priority: .userInitiated) {
                try Self.withAccess(to: url) {
                    let target = SSM4ReferenceCatalog.canonicalSourceURL(url)
                    let isJSON = target.pathExtension.lowercased() == "json"
                        && (try? target.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
                    let installation = isJSON ? nil : try SSM4Installation(sourceURL: target)
                    // Older versions saved only the OS bookmark and profile. Continue to honor that pair.
                    let restoreProfile = previousSource == target.path || (restoringBookmark && previousSource == nil)
                    let profile = installation?.profiles.first { restoreProfile && $0.identityComponents == storedProfile }
                        ?? installation?.preferredProfile
                    let catalog: SSM4ReferenceCatalog
                    if let installation, let profile {
                        catalog = try installation.catalog(for: profile.id, language: language)
                    } else if isJSON {
                        let data = try Data(contentsOf: target, options: .mappedIfSafe)
                        catalog = try JSONDecoder().decode(SSM4ReferenceCatalog.self, from: data)
                    } else {
                        throw SSM4Installation.ImportError.databaseNotFound
                    }
                    let bookmark = (try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess]))
                        ?? (try? url.bookmarkData())
                    return (Selection(url: target, accessURL: url, installation: installation, profile: profile, catalog: catalog), bookmark)
                }
            }.value
            selection = selected
            UserDefaults.standard.set(bookmark, forKey: Self.bookmarkKey)
            UserDefaults.standard.set(selected.profile?.identityComponents, forKey: Self.profileKey)
            UserDefaults.standard.set(selected.url.path, forKey: Self.profileSourceKey)
            hasBookmark = bookmark != nil
            if bookmark == nil { message = "SSM4 data is open. Select it again after restarting the app." }
        } catch {
            message = "Could not open the SSM4 data: \(error.localizedDescription)"
        }
    }

    func selectProfile(_ profile: SSM4Installation.Profile) async {
        guard let selection, selection.profile?.id != profile.id else { return }
        await reload(selection, profile: profile, language: language)
    }

    func selectLanguage(_ language: SSM4Installation.LabelLanguage) async {
        guard self.language != language, !isLoading else { return }
        if let selection, let profile = selection.profile {
            await reload(selection, profile: profile, language: language)
        } else {
            setLanguage(language)
        }
    }

    private func reload(_ selection: Selection, profile: SSM4Installation.Profile,
                        language: SSM4Installation.LabelLanguage) async {
        guard !isLoading, let installation = selection.installation else { return }
        isLoading = true
        message = nil
        defer { isLoading = false }
        do {
            let catalog = try await Task.detached(priority: .userInitiated) {
                try Self.withAccess(to: selection.accessURL) { try installation.catalog(for: profile.id, language: language) }
            }.value
            self.selection = Selection(url: selection.url, accessURL: selection.accessURL, installation: installation, profile: profile, catalog: catalog)
            UserDefaults.standard.set(profile.identityComponents, forKey: Self.profileKey)
            setLanguage(language)
        } catch {
            message = "Could not open \(profile.title): \(error.localizedDescription)"
        }
    }

    private func setLanguage(_ language: SSM4Installation.LabelLanguage) {
        self.language = language
        UserDefaults.standard.set(language.rawValue, forKey: Self.languageKey)
    }

    func clear() {
        guard !isLoading else { return }
        didRestore = true
        selection = nil
        message = nil
        UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        UserDefaults.standard.removeObject(forKey: Self.profileKey)
        UserDefaults.standard.removeObject(forKey: Self.profileSourceKey)
        hasBookmark = false
    }

    func open(_ result: Result<URL, Error>) async {
        switch result {
        case .success(let url):
            await open(url)
        case .failure(let error) where (error as NSError).code != NSUserCancelledError:
            message = error.localizedDescription
        case .failure: break
        }
    }

    nonisolated static func withAccess<T>(to url: URL, _ operation: () throws -> T) rethrows -> T {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try operation()
    }
}
