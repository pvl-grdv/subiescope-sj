import Foundation
import SSMKit

enum SnapshotCommand {
    private static let help = """
    usage: subiescope-cli snapshots list [--json] [--directory PATH]
           subiescope-cli snapshots latest [--modules | --module ID] [--json] [--directory PATH]
           subiescope-cli snapshots show UUID [--modules | --module ID] [--json] [--directory PATH]
           subiescope-cli snapshots open FILE [--modules | --module ID] [--json]
      list       List the snapshots saved with Save Snapshot, newest first.
      latest     Show the last diagnostic session.
      show UUID  Show a saved snapshot by its ID from list.
      open FILE  Read a diagnostic snapshot JSON file without importing it.
      --modules  List the modules with recorded results in this snapshot.
      --module   Show the recorded reports and rows for an ID from --modules.
    By default the command reads the desktop app's diagnostic snapshots.
    """

    private struct Summary: Encodable {
        let id: UUID
        let vehicle: DiagnosticSnapshot.Vehicle
        let capturedAt: Date
        let reportCount: Int
    }

    private enum ModuleSelection {
        case index
        case results(String)
    }

    private struct ModuleSummary: Encodable {
        let id: String
        let name: String
        let reportCount: Int
    }

    private struct ModuleResponse<Module: Encodable>: Encodable {
        let snapshotID: UUID
        let vehicle: DiagnosticSnapshot.Vehicle
        let capturedAt: Date?
        let modules: [Module]

        init(_ snapshot: DiagnosticSnapshot, modules: [Module]) {
            self.snapshotID = snapshot.id
            self.vehicle = snapshot.vehicle
            self.capturedAt = snapshot.reports.isEmpty ? nil : snapshot.date
            self.modules = modules
        }
    }

    static func run(_ arguments: [String]) throws {
        if arguments == ["--help"] || arguments == ["help"] {
            print(help)
            return
        }
        var args = arguments[...]
        guard let action = args.popFirst(), ["list", "latest", "show", "open"].contains(action) else { fail(help) }
        var id: UUID?
        var file: URL?
        if action == "show" {
            guard let value = args.popFirst(), let uuid = UUID(uuidString: value) else {
                fail("snapshots show needs a saved snapshot UUID from snapshots list")
            }
            id = uuid
        } else if action == "open" {
            guard let path = args.popFirst(), !path.isEmpty, !path.hasPrefix("--") else {
                fail("snapshots open needs a diagnostic snapshot JSON file")
            }
            file = URL(fileURLWithPath: path)
        }
        var json = false
        var directory: URL?
        var moduleSelection: ModuleSelection?
        while let option = args.popFirst() {
            switch option {
            case "--json" where !json:
                json = true
            case "--directory" where directory == nil:
                guard file == nil else { fail("snapshots open takes a file path and cannot use --directory") }
                guard let path = args.popFirst(), !path.isEmpty, !path.hasPrefix("--") else {
                    fail("--directory needs a path")
                }
                directory = URL(fileURLWithPath: path, isDirectory: true)
            case "--modules", "--module":
                guard action != "list" else { fail("\(option) requires snapshots latest, show UUID, or open FILE") }
                guard moduleSelection == nil else { fail("choose only one of --modules or --module ID") }
                if option == "--modules" {
                    moduleSelection = .index
                } else {
                    guard let id = args.popFirst(), !id.isEmpty, !id.hasPrefix("--") else {
                        fail("--module needs an ID from --modules")
                    }
                    moduleSelection = .results(id)
                }
            default:
                fail("unexpected snapshot option: \(option)\n\(help)")
            }
        }

        let store = DiagnosticSnapshotStore(directory: directory ?? DiagnosticSnapshotStore.defaultDirectory)
        if action == "list" {
            let snapshots = try store.loadSaved { url, error in
                let warning = "warning: Could not read \(url.lastPathComponent): \(error.localizedDescription)\n"
                FileHandle.standardError.write(Data(warning.utf8))
            }
            if json {
                try printJSON(snapshots.map {
                    Summary(id: $0.id, vehicle: $0.vehicle, capturedAt: $0.date, reportCount: $0.reports.count)
                })
            } else if snapshots.isEmpty {
                print("No saved snapshots.")
            } else {
                for snapshot in snapshots {
                    print("\(snapshot.id.uuidString)\t\(snapshot.date.ISO8601Format())\t\(snapshot.vehicle.displayName)")
                }
            }
            return
        }

        let snapshot: DiagnosticSnapshot
        if let file {
            snapshot = try DiagnosticSnapshot.load(from: file)
        } else if let id {
            guard let saved = try store.loadSaved(id: id) else { fail("no saved snapshot with ID \(id)") }
            snapshot = saved
        } else {
            guard let latest = try store.loadLatest() else { fail("no last diagnostic session") }
            snapshot = latest
        }
        if let moduleSelection {
            try showModules(moduleSelection, from: snapshot, json: json)
        } else if json {
            try printJSON(snapshot)
        } else {
            print("\(snapshot.vehicle.displayName) · \(snapshot.date.ISO8601Format()) · \(snapshot.id.uuidString)")
            printReports(snapshot.reports)
        }
    }

    private static func showModules(_ selection: ModuleSelection, from snapshot: DiagnosticSnapshot, json: Bool) throws {
        let modules = snapshot.blockResults
        let date = snapshot.reports.isEmpty ? "" : " · \(snapshot.date.ISO8601Format())"
        let heading = "\(snapshot.vehicle.displayName)\(date) · \(snapshot.id.uuidString)"
        switch selection {
        case .index:
            let summaries = modules.map { ModuleSummary(id: $0.id, name: $0.name, reportCount: $0.reports.count) }
            if json {
                try printJSON(ModuleResponse(snapshot, modules: summaries))
            } else {
                print(heading)
                if summaries.isEmpty {
                    print("No recorded module results.")
                } else {
                    print("ID\tModule\tReports")
                    for module in summaries {
                        print("\(module.id)\t\(module.name)\t\(module.reportCount)")
                    }
                }
            }
        case .results(let id):
            guard let module = modules.first(where: { $0.id == id }) else {
                fail("no recorded module with ID \(id) in this snapshot. Use --modules to list available IDs.")
            }
            if json {
                try printJSON(ModuleResponse(snapshot, modules: [module]))
            } else {
                print(heading)
                print("\(module.name) [\(module.id)]")
                printReports(module.reports)
            }
        }
    }

    private static func printReports(_ reports: [DiagnosticSnapshot.Report]) {
        for report in reports {
            print("\n\(report.title) [\(report.section.rawValue)] · \(report.capturedAt.ISO8601Format())")
            for row in report.rows {
                let detail = row.detail.map { " (\($0))" } ?? ""
                print("  \(row.label): \(row.value)\(detail)")
            }
            if let note = report.note { print("  \(note)") }
        }
    }

    private static func printJSON<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var field = encoder.singleValueContainer()
            try field.encode(DiagnosticSnapshot.timestampString(for: date))
        }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(value), as: UTF8.self))
    }
}
