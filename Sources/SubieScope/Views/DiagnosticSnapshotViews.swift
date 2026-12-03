import SSMKit
import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticSnapshotHeader: View {
    @Environment(AppModel.self) private var model
    @Environment(DiagnosticWorkspace.self) private var workspace
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                if let snapshot = workspace.displayed {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(snapshot.vehicle.displayName)
                            .font(.callout.weight(.semibold))
                        Text("\(status(snapshot)) · \(snapshot.date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if workspace.isShowingSaved {
                    Button("Return to Last Session") { workspace.closeSnapshot() }
                } else {
                    Button(locale.language.languageCode?.identifier == "ru" ? "Сохранить снимок" : "Save Snapshot",
                           systemImage: "tray.and.arrow.down") { workspace.saveLatest() }
                        .disabled(workspace.latest == nil)
                }
            }
            if let message = workspace.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func status(_ snapshot: DiagnosticSnapshot) -> String {
        let russian = locale.language.languageCode?.identifier == "ru"
        if workspace.isShowingSaved { return russian ? "Сохранённый снимок" : "Saved Snapshot" }
        if workspace.isCurrent(snapshot, model: model) { return russian ? "Текущий сеанс" : "Current Session" }
        return russian ? "Последний сеанс" : "Last Session"
    }
}

struct DiagnosticReportsView: View {
    let reports: [DiagnosticSnapshot.Report]
    let showsEmptyState: Bool

    init(snapshot: DiagnosticSnapshot?, section: DiagnosticSnapshot.Section,
         excluding: Set<String> = [], showsEmptyState: Bool = true) {
        reports = snapshot?.reports.filter { $0.section == section && !excluding.contains($0.id) } ?? []
        self.showsEmptyState = showsEmptyState
    }

    init(reports: [DiagnosticSnapshot.Report]) {
        self.reports = reports
        showsEmptyState = true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(reports.enumerated()), id: \.offset) { _, report in
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(report.capturedAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                        if report.id == "battery-and-charging", report.section == .checks {
                            let voltages = report.rows.compactMap(\.measurement)
                            if !voltages.isEmpty {
                                ChargingVoltageGauges(measurements: voltages)
                            }
                        }
                        ForEach(Array(report.rows.enumerated()), id: \.offset) { _, row in
                            LabeledContent {
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(row.value)
                                    if let detail = row.detail, !detail.isEmpty {
                                        Text(detail).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .multilineTextAlignment(.trailing)
                            } label: {
                                Text(row.label)
                            }
                        }
                        if let note = report.note {
                            Text(note).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Text(report.title)
                }
            }
            if showsEmptyState && reports.isEmpty {
                Text("This snapshot has no results for this section.").foregroundStyle(.secondary)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct DiagnosticSnapshotResultsView: View {
    let snapshot: DiagnosticSnapshot
    var section: DiagnosticSnapshot.Section?

    var body: some View {
        BlockFilter(snapshot: snapshot, section: section)
            .id(snapshot.id)
    }

    private struct BlockFilter: View {
        let snapshot: DiagnosticSnapshot
        let section: DiagnosticSnapshot.Section?
        @State private var selectedID: String?

        var body: some View {
            let groups = snapshot.blockResults.filter { group in
                section == nil || group.reports.contains { $0.section == section }
            }
            let selected = groups.first { $0.id == selectedID }
            let reports = (selected?.reports ?? snapshot.reports).filter { section == nil || $0.section == section }
            VStack(alignment: .leading, spacing: 14) {
                if !groups.isEmpty {
                    Picker("Block", selection: Binding(get: { selected?.id }, set: { selectedID = $0 })) {
                        Text("All Blocks").tag(nil as String?)
                        ForEach(groups, id: \.id) { group in
                            Text(optionTitle(group, among: groups)).tag(Optional(group.id))
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: 420, alignment: .leading)
                }
                ScrollView {
                    DiagnosticReportsView(reports: reports)
                        .padding(2)
                }
                .id(selected?.id)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }

        private func optionTitle(_ group: DiagnosticSnapshot.BlockResult,
                                 among groups: [DiagnosticSnapshot.BlockResult]) -> String {
            if groups.contains(where: { $0.id != group.id && $0.name == group.name }) {
                return "\(group.name) · \(group.id)"
            }
            return group.name
        }
    }
}

struct DiagnosticArchiveSection: View {
    @Environment(DiagnosticWorkspace.self) private var workspace
    var section: DiagnosticSnapshot.Section?

    var body: some View {
        if let snapshot = workspace.displayed {
            DiagnosticSnapshotResultsView(snapshot: snapshot, section: section)
                .padding(14)
        }
    }
}

struct RecordingsWorkspaceView: View {
    @Environment(\.locale) private var locale
    @Environment(DiagnosticWorkspace.self) private var workspace

    var body: some View {
        @Bindable var workspace = workspace
        VStack(spacing: 0) {
            Picker("Recording type", selection: $workspace.navigation.showingSnapshots) {
                Text("Logs").tag(false)
                Text(locale.language.languageCode?.identifier == "ru" ? "Диагностические снимки" : "Diagnostic Snapshots")
                    .tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(10)
            Divider()
            if workspace.navigation.showingSnapshots {
                DiagnosticSnapshotHistoryView()
            } else {
                LogsView()
            }
        }
    }
}

private struct DiagnosticSnapshotHistoryView: View {
    @Environment(AppModel.self) private var model
    @Environment(DiagnosticWorkspace.self) private var workspace

    @State private var importing = false
    @State private var importError: String?

    private var selected: DiagnosticSnapshot? {
        workspace.navigation.previewSnapshot.flatMap { id in workspace.saved.first { $0.id == id } }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Import Snapshot…", systemImage: "square.and.arrow.down") { importing = true }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            Divider()
            history
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                _ = try workspace.importSnapshot(from: url)
            } catch {
                if (error as? CocoaError)?.code != .userCancelled { importError = error.localizedDescription }
            }
        }
        .alert("Couldn’t import snapshot", isPresented: Binding(
            get: { importError != nil }, set: { if !$0 { importError = nil } }
        )) {
            Button("OK") { importError = nil }
        } message: {
            Text(importError ?? "")
        }
    }

    @ViewBuilder private var history: some View {
        @Bindable var workspace = workspace
        if workspace.saved.isEmpty {
            ContentUnavailableView("No saved snapshots", systemImage: "tray",
                description: Text(workspace.message ?? "Use Save Snapshot in Blocks, Trouble Codes, or Checks."))
        } else {
            HStack(spacing: 0) {
                List(workspace.saved, selection: $workspace.navigation.previewSnapshot) { snapshot in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(snapshot.vehicle.displayName)
                        Text(snapshot.date.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .tag(snapshot.id)
                }
                .frame(minWidth: 190, idealWidth: 245, maxWidth: 300)
                Divider()
                if let selected {
                    VStack(alignment: .leading, spacing: 14) {
                        Button("Open in Diagnostics", systemImage: "arrow.right") { open(selected) }
                        DiagnosticSnapshotResultsView(snapshot: selected)
                    }
                    .padding(16)
                } else {
                    ContentUnavailableView("Select a snapshot", systemImage: "tray")
                }
            }
            .onAppear {
                if selected == nil { workspace.navigation.previewSnapshot = workspace.saved.first?.id }
            }
        }
    }

    private func open(_ snapshot: DiagnosticSnapshot) {
        workspace.open(snapshot)
        workspace.showCodeCatalog = false
        model.section = snapshot.reports.contains { $0.section == .modules } ? .ecuInfo
            : snapshot.reports.contains { $0.section == .codes } ? .diagnostics : .recipes
    }
}
