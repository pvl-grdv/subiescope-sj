import SSMKit
import SwiftUI

struct DiagnosticCodesView: View {
    @Environment(AppModel.self) private var model
    @Environment(DiagnosticWorkspace.self) private var workspace

    var body: some View {
        @Bindable var workspace = workspace
        VStack(spacing: 0) {
            Picker("Trouble code view", selection: $workspace.showCodeCatalog) {
                Text("Results").tag(false)
                Text("Reference").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(10)
            Divider()
            if workspace.showCodeCatalog {
                DiagnosticCodeCatalog()
            } else if workspace.isShowingSaved || (model.connection.isConnected == false &&
                      workspace.displayed?.reports.contains(where: { $0.section == .codes }) == true) {
                DiagnosticArchiveSection(section: .codes)
            } else {
                DiagnosticsView()
            }
        }
    }
}

private struct DiagnosticCodeCatalog: View {
    @Environment(DiagnosticWorkspace.self) private var workspace
    @Environment(SSM4ReferenceSource.self) private var source
    @Environment(\.openSettings) private var openSettings
    @State private var query = ""

    private struct Row: Identifiable {
        let id: Int
        let block: String
        let code: String
        let description: String
    }

    var body: some View {
        if let selection = source.selection {
            let catalog = selection.catalog
            let blocks = catalog.ecus.indices.filter { !catalog.ecus[$0].dtc.isEmpty }
            let selected = workspace.navigation.codeBlock.flatMap { selection.index(for: $0) }
                .flatMap { blocks.contains($0) ? $0 : nil }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Catalog definitions · \(catalog.profile)")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Block", selection: Binding<Int?>(
                        get: { selected }, set: { workspace.selectCodeBlock($0, in: selection) }
                    )) {
                        Text("All Blocks").tag(nil as Int?)
                        ForEach(blocks, id: \.self) { index in
                            let ecu = catalog.ecus[index]
                            Text("\(ecu.system) · \(ecu.id)").tag(Optional(index))
                        }
                    }
                    .fixedSize()
                }
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && selected == nil {
                    ContentUnavailableView("Look Up a Code", systemImage: "magnifyingglass",
                                           description: Text("Search by code or description, or choose a block."))
                } else {
                    let results = rows(in: (selected.map { [$0] } ?? blocks).map { catalog.ecus[$0] })
                    Table(results) {
                        TableColumn("Code", value: \.code).width(min: 80, ideal: 90)
                        TableColumn("Description", value: \.description)
                        TableColumn("Block", value: \.block).width(min: 100, ideal: 175)
                    }
                    .overlay {
                        if results.isEmpty {
                            Text("No matching code definitions").foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .searchable(text: $query, prompt: "Search codes and descriptions")
        } else if source.isLoading {
            ProgressView("Loading diagnostic data…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label("No SSM4 Diagnostic Data", systemImage: "books.vertical")
            } description: {
                Text(source.message ?? "Choose a local database or exported catalog to look up Subaru code definitions.")
            } actions: {
                Button("Choose Diagnostic Data…") {
                    workspace.settingsTab = .definitions
                    openSettings()
                }
            }
        }
    }

    private func rows(in blocks: [SSM4ReferenceCatalog.ECU]) -> [Row] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var result: [Row] = []
        for ecu in blocks {
            for entry in ecu.dtc where text.isEmpty || entry.code.localizedCaseInsensitiveContains(text) ||
                entry.label.localizedCaseInsensitiveContains(text) {
                result.append(.init(id: result.count, block: "\(ecu.system) · \(ecu.id)",
                                    code: entry.code, description: entry.label))
            }
        }
        return result
    }
}
