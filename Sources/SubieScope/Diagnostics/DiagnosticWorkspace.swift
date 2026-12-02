#if os(macOS)
import Foundation
import Observation
import SSMKit

@MainActor
@Observable
final class DiagnosticWorkspace {
    struct Context {
        fileprivate let id: UUID
        fileprivate let vehicle: DiagnosticSnapshot.Vehicle
    }

    private struct SessionKey: Equatable {
        let generation: UInt64
        let profileID: String?
        let sourceURL: URL?
    }

    private let store = DiagnosticSnapshotStore()
    private var activeSession: (key: SessionKey, id: UUID)?
    private var attemptedRestore = false
    private(set) var latest: DiagnosticSnapshot?
    private(set) var saved: [DiagnosticSnapshot] = []
    private(set) var openedSnapshot: DiagnosticSnapshot?
    private(set) var message: String?

    var navigation = DiagnosticNavigation.load() {
        didSet { if navigation != oldValue { navigation.save() } }
    }
    var showCodeCatalog: Bool {
        get { navigation.codeReference }
        set { navigation.codeReference = newValue }
    }
    var settingsTab: DiagnosticSettingsTab = .general

    var displayed: DiagnosticSnapshot? { openedSnapshot ?? latest }
    var isShowingSaved: Bool { openedSnapshot != nil }

    func selectProcedure(_ reference: SSM4ReferenceCatalog.ServiceProcedureReference,
                         in selection: SSM4ReferenceSource.Selection, filterToBlock: Bool) {
        let block = selection.bookmark(for: selection.catalog.ecus[reference.ecuIndex])
        navigation.procedure = .init(id: reference.id, block: block, filterToBlock: filterToBlock)
        navigation.checksPage = DiagnosticChecksPage.procedures.rawValue
    }

    func selectCodeBlock(_ index: Int?, in selection: SSM4ReferenceSource.Selection) {
        navigation.codeBlock = index.map { selection.bookmark(for: selection.catalog.ecus[$0]) }
        navigation.codeFilter = nil
    }

    func restore() {
        guard !attemptedRestore else { return }
        attemptedRestore = true
        do {
            latest = try store.loadLatest()
        } catch {
            message = "Could not restore the last diagnostic session: \(error.localizedDescription)"
        }
        do {
            var unreadable = 0
            saved = try store.loadSaved { _, _ in unreadable += 1 }
            if let id = navigation.openedSnapshot {
                openedSnapshot = saved.first { $0.id == id }
                if openedSnapshot == nil {
                    navigation.openedSnapshot = nil
                    message = "The previously opened snapshot is unavailable."
                }
            }
            if unreadable > 0, message == nil {
                message = "Could not open \(unreadable) saved diagnostic snapshot(s)."
            }
        } catch {
            message = "Could not open saved diagnostic snapshots: \(error.localizedDescription)"
        }
    }

    func context(model: AppModel, source: SSM4ReferenceSource) -> Context {
        let (key, vehicle) = vehicleContext(model: model, source: source)
        if let session = activeSession, session.key == key {
            return Context(id: session.id, vehicle: vehicle)
        }
        let id = UUID()
        activeSession = (key, id)
        return Context(id: id, vehicle: vehicle)
    }

    private func vehicleContext(model: AppModel, source: SSM4ReferenceSource)
        -> (SessionKey, DiagnosticSnapshot.Vehicle)
    {
        let vin = model.obdInfo?.vin ?? (model.mode == .ssm ? Self.validVIN(model.vinState) : nil)
        let profile = source.selection?.profile
        let installation = source.selection?.installation
        let profileApplies = profile.map { chosen in
            guard let vin else { return model.mode == .obd && model.selectedAdapterID == AppModel.nativeOpenPortID }
            return installation?.profiles(matchingVIN: vin).contains(where: { $0.id == chosen.id }) == true
        } ?? false
        let demo = model.isDemo || (model.mode == .obd && model.selectedAdapterID == AppModel.demoOBDID)
        let profileID = profileApplies && !demo ? profile?.id : nil
        let name: String
        if demo {
            name = "Demo car"
        } else if profileApplies, let profile {
            name = "\(profile.title) · \(profile.region)" + (vin == nil ? " (selected profile)" : "")
        } else if let selected = model.activePassiveProfile, vin == nil {
            name = "\(selected.title) (selected profile)"
        } else {
            name = model.knownECUDescription ?? (vin == nil ? "Unidentified vehicle" : "Vehicle")
        }
        let key = SessionKey(generation: model.connectionGeneration, profileID: profileID,
                             sourceURL: profileID == nil ? nil : source.selection?.url)
        return (key, .init(name: name, profileID: profileID, vin: demo ? nil : vin))
    }

    func record(_ report: DiagnosticSnapshot.Report, model: AppModel, source: SSM4ReferenceSource,
                vehicle: DiagnosticSnapshot.Vehicle? = nil) {
        let captured = context(model: model, source: source)
        record(report, context: Context(id: captured.id, vehicle: vehicle ?? captured.vehicle))
    }

    func record(_ report: DiagnosticSnapshot.Report, context: Context) {
        guard context.id == activeSession?.id else { return }
        restore()
        do {
            latest = try store.record(sessionID: context.id, vehicle: context.vehicle, report: report)
            message = nil
        } catch {
            message = "Could not save the last diagnostic session: \(error.localizedDescription)"
        }
    }

    func recordEngineCodes(context: Context, id: String, title: String, capturedAt: Date,
                           groups: [(status: String, codes: [DiagnosticCodeDefinition])],
                           frame: FreezeFrame? = nil, lines: [FreezeFrame.Line] = [], note: String? = nil,
                           block: DiagnosticSnapshot.Block = .engine) {
        let codes = groups.flatMap { group in
            group.codes.map { DiagnosticSnapshot.Row(label: $0.code, value: group.status, detail: $0.title) }
        }
        let readings = lines.map { DiagnosticSnapshot.Row(label: $0.name, value: $0.value, detail: $0.description) }
        let empty = codes.isEmpty ? [DiagnosticSnapshot.Row(label: "Trouble codes", value: "No codes reported")] : []
        let frameHeading = frame.map { [DiagnosticSnapshot.Row(label: "Freeze frame", value: $0.code)] } ?? []
        record(.init(id: id, section: .codes, title: title, capturedAt: capturedAt,
                     rows: codes + empty + frameHeading + readings, note: note, block: block), context: context)
    }

    func isCurrent(_ snapshot: DiagnosticSnapshot, model: AppModel) -> Bool {
        model.connection.isConnected && activeSession?.id == snapshot.id &&
            activeSession?.key == vehicleContext(model: model, source: model.ssm4Source).0
    }

    func saveLatest() {
        guard !isShowingSaved, let latest else { return }
        do {
            let snapshot = try store.save(latest)
            saved.insert(snapshot, at: 0)
            message = "Snapshot saved in Recorded Logs."
        } catch {
            message = "Could not save the snapshot: \(error.localizedDescription)"
        }
    }

    func open(_ snapshot: DiagnosticSnapshot) {
        openedSnapshot = snapshot
        navigation.openedSnapshot = snapshot.id
        message = nil
    }

    @discardableResult
    func importSnapshot(from url: URL) throws -> DiagnosticSnapshot {
        restore()
        let imported = try SSM4ReferenceSource.withAccess(to: url) { try store.importSaved(from: url) }
        if !saved.contains(where: { $0.id == imported.id }) {
            saved.append(imported)
            saved.sort { $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date > $1.date }
        }
        navigation.previewSnapshot = imported.id
        return imported
    }

    func closeSnapshot() {
        openedSnapshot = nil
        navigation.openedSnapshot = nil
        message = nil
    }

    private static func validVIN(_ value: String) -> String? {
        let vin = value.uppercased()
        guard vin.utf8.count == 17, vin.utf8.allSatisfy({
            (48...57).contains($0) || ((65...90).contains($0) && ![73, 79, 81].contains($0))
        }) else { return nil }
        return vin
    }
}

enum DiagnosticSettingsTab: Hashable {
    case general, wideband, definitions, about
}
#endif
