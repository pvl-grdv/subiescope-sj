import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Completed diagnostic reports from a single connection, separate from live state and catalog definitions.
public struct DiagnosticSnapshot: Codable, Equatable, Sendable, Identifiable {
    public struct Vehicle: Codable, Equatable, Sendable {
        public let name: String
        public let profileID: String?
        public let vin: String?

        public var displayName: String {
            vin.map { "\(name) · VIN \($0.suffix(6))" } ?? name
        }

        public init(name: String, profileID: String? = nil, vin: String? = nil) {
            self.name = name
            self.profileID = profileID
            self.vin = vin
        }
    }

    public enum Section: String, Codable, Sendable {
        case modules, codes, checks
    }

    public struct Measurement: Codable, Equatable, Sendable {
        public let id: String
        public let value: Double
        public let unit: String
        public let measuredAt: Date?

        public init(id: String, value: Double, unit: String, measuredAt: Date? = nil) {
            self.id = id
            self.value = value
            self.unit = unit
            self.measuredAt = measuredAt
        }
    }

    public struct Row: Codable, Equatable, Sendable {
        public let label: String
        public let value: String
        public let detail: String?
        public let block: Block?

        public let measurement: Measurement?

        public init(label: String, value: String, detail: String? = nil, block: Block? = nil,
                    measurement: Measurement? = nil) {
            self.label = label
            self.value = value
            self.detail = detail
            self.block = block
            self.measurement = measurement
        }
    }

    public struct Report: Codable, Equatable, Sendable, Identifiable {
        public let id: String
        public let section: Section
        public let title: String
        public let capturedAt: Date
        public let rows: [Row]
        public let note: String?
        public let block: Block?

        public init(id: String, section: Section, title: String, capturedAt: Date = Date(),
                    rows: [Row], note: String? = nil, block: Block? = nil) {
            self.id = id
            self.section = section
            self.title = title
            self.capturedAt = capturedAt
            self.rows = rows
            self.note = note
            self.block = block
        }
    }

    public let id: UUID
    public let vehicle: Vehicle
    public let reports: [Report]

    public var date: Date { reports.map(\.capturedAt).max() ?? .distantPast }

    public init(id: UUID, vehicle: Vehicle, reports: [Report]) {
        self.id = id
        self.vehicle = vehicle
        self.reports = reports
    }
}

/// Owns only the files in its diagnostic snapshot directory.
public struct DiagnosticSnapshotStore: Sendable {
    private static let updateLock = NSLock()
    private let directory: URL
    private var latestURL: URL { directory.appendingPathComponent("latest.json") }
    private var savedDirectory: URL { directory.appendingPathComponent("Saved", isDirectory: true) }
    private var corruptDirectory: URL { directory.appendingPathComponent("Corrupt", isDirectory: true) }

    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SubieScope", isDirectory: true)
            .appendingPathComponent("Diagnostic Snapshots", isDirectory: true)
    }

    public init(directory: URL = DiagnosticSnapshotStore.defaultDirectory) {
        self.directory = directory
    }

    public func loadLatest() throws -> DiagnosticSnapshot? {
        try readLatest(preservingMalformed: false)
    }

    public func loadSaved(id: UUID) throws -> DiagnosticSnapshot? {
        let url = savedDirectory.appendingPathComponent("\(id.uuidString).json")
        do {
            return try readSaved(at: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private func readSaved(at url: URL) throws -> DiagnosticSnapshot {
        let snapshot = try JSONDecoder().decode(DiagnosticSnapshot.self, from: Data(contentsOf: url))
        guard UUID(uuidString: url.deletingPathExtension().lastPathComponent) == snapshot.id else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return snapshot
    }

    public func loadSaved(onUnreadable: (URL, Error) -> Void = { _, _ in }) throws -> [DiagnosticSnapshot] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: savedDirectory.path) else { return [] }
        return try manager.contentsOfDirectory(at: savedDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
            .compactMap { url -> DiagnosticSnapshot? in
                do {
                    return try readSaved(at: url)
                } catch {
                    onUnreadable(url, error)
                    return nil
                }
            }
            .sorted { left, right in
                if left.date != right.date { return left.date > right.date }
                return left.id.uuidString < right.id.uuidString
            }
    }

    /// A new session starts with its own reports. Finishing one read need not wait for the rest of the session.
    public func record(sessionID: UUID, vehicle: DiagnosticSnapshot.Vehicle,
                       report: DiagnosticSnapshot.Report) throws -> DiagnosticSnapshot {
        Self.updateLock.lock()
        defer { Self.updateLock.unlock() }
        let latest = try readLatest(preservingMalformed: true)
        var reports = latest?.id == sessionID ? latest?.reports ?? [] : []
        if let index = reports.firstIndex(where: {
            $0.section == report.section && $0.id == report.id && $0.block?.id == report.block?.id
        }) {
            if reports[index].capturedAt > report.capturedAt, let latest { return latest }
            reports[index] = report
        } else {
            reports.append(report)
        }
        let snapshot = DiagnosticSnapshot(id: sessionID, vehicle: vehicle, reports: reports)
        try ensureDirectory(directory)
        try write(JSONEncoder().encode(snapshot), to: latestURL)
        return snapshot
    }

    /// A manual save captures a copy at this point in time and survives future reads and connections.
    public func save(_ snapshot: DiagnosticSnapshot) throws -> DiagnosticSnapshot {
        let saved = DiagnosticSnapshot(id: UUID(), vehicle: snapshot.vehicle, reports: snapshot.reports)
        try ensureDirectory(directory)
        try ensureDirectory(savedDirectory)
        try write(JSONEncoder().encode(saved), to: savedDirectory.appendingPathComponent("\(saved.id.uuidString).json"))
        return saved
    }

    /// Import a portable snapshot without replacing the current session or an existing archive entry.
    public func importSaved(from source: URL) throws -> DiagnosticSnapshot {
        let snapshot = try DiagnosticSnapshot.load(from: source)
        try ensureDirectory(directory)
        try ensureDirectory(savedDirectory)
        let destination = savedDirectory.appendingPathComponent("\(snapshot.id.uuidString).json")
        do {
            try write(JSONEncoder().encode(snapshot), to: destination, replacingExisting: false)
        } catch {
            guard let existing = try loadSaved(id: snapshot.id) else { throw error }
            guard existing == snapshot else { throw DiagnosticSnapshotFileError.conflictingID(snapshot.id) }
        }
        return snapshot
    }

    private func readLatest(preservingMalformed: Bool) throws -> DiagnosticSnapshot? {
        guard FileManager.default.fileExists(atPath: latestURL.path) else { return nil }
        let data = try Data(contentsOf: latestURL)
        do {
            return try JSONDecoder().decode(DiagnosticSnapshot.self, from: data)
        } catch is DecodingError where preservingMalformed {
            try ensureDirectory(directory)
            try ensureDirectory(corruptDirectory)
            try write(data, to: corruptDirectory.appendingPathComponent("latest-\(UUID().uuidString).json"))
            return nil
        }
    }

    private func ensureDirectory(_ url: URL) throws {
        let manager = FileManager.default
        #if canImport(Darwin) || canImport(Glibc)
        try manager.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let permissions = try manager.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        if permissions != 0o700 {
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        #else
        try manager.createDirectory(at: url, withIntermediateDirectories: true)
        #endif
    }

    private func write(_ data: Data, to url: URL, replacingExisting: Bool = true) throws {
        #if canImport(Darwin) || canImport(Glibc)
        // Set permissions on an adjacent temporary file before publishing the complete file.
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        let manager = FileManager.default
        defer { try? manager.removeItem(at: temporary) }
        try data.write(to: temporary, options: .withoutOverwriting)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        let result = temporary.withUnsafeFileSystemRepresentation { source in
            url.withUnsafeFileSystemRepresentation { destination in
                replacingExisting ? rename(source, destination) : link(source, destination)
            }
        }
        if result != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        #else
        try data.write(to: url, options: replacingExisting ? .atomic : .withoutOverwriting)
        #endif
    }
}
