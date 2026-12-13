import SSMKit
import SwiftUI

enum DiagnosticChecksPage: String, CaseIterable, Identifiable {
    case guided = "Guided Checks"
    case battery = "Battery & Charging"
    case comparisons = "CAN Comparisons"
    case moduleRecordings = "CAN Read Sets"
    case tirePressure = "Tire Pressure"
    case telematics = "Telematics"
    case procedures = "Service References"

    var id: Self { self }

    func title(in locale: Locale) -> String {
        guard locale.language.languageCode?.identifier == "ru" else { return rawValue }
        switch self {
        case .comparisons: return "Сверка CAN"
        case .moduleRecordings: return "Наборы чтений CAN"
        case .tirePressure: return "Давление в шинах"
        case .telematics: return "Телематика"
        default: return rawValue
        }
    }
}

struct DiagnosticChecksView: View {
    @Environment(AppModel.self) private var model
    @Environment(DiagnosticWorkspace.self) private var workspace
    @Environment(SSM4ReferenceSource.self) private var source

    @Environment(\.locale) private var locale

    private var page: DiagnosticChecksPage {
        if model.recipeRun?.isRunning == true { return .guided }
        if let restored = workspace.navigation.checksPage.flatMap(DiagnosticChecksPage.init(rawValue:)) {
            return restored
        }
        guard model.recipeRun == nil,
              let last = workspace.displayed?.reports.filter({ $0.section == .checks })
                  .max(by: { $0.capturedAt < $1.capturedAt }) else { return .guided }
        if last.id == DCMFactoryModeCheck.reportID { return .telematics }
        if last.id == ForesterSJComparison.Kind.tirePressure.reportID { return .tirePressure }
        return ForesterSJComparison.Kind.allCases.contains { $0.reportID == last.id } ? .comparisons : .battery
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Check type", selection: Binding(get: { page }, set: { workspace.navigation.checksPage = $0.rawValue })) {
                ForEach(DiagnosticChecksPage.allCases) { page in Text(page.title(in: locale)).tag(page) }
            }
            .pickerStyle(.segmented)
            .disabled(model.recipeRun?.isRunning == true)
            .frame(maxWidth: 710)
            .padding(12)

            Divider()
            switch page {
            case .guided:
                RecipesView()
            case .battery:
                SSM4ChargingCheckView(check: source.selection?.catalog.chargingCheck)
            case .comparisons:
                ForesterSJComparisonView()
            case .moduleRecordings:
                ForesterSJModuleRecordingView()
            case .tirePressure:
                ForesterSJComparisonView(fixedKind: .tirePressure)
            case .telematics:
                DCMFactoryModeView()
            case .procedures:
                SSM4ServiceReferencesView()
            }
        }
        .onChange(of: model.recipeRun?.recipe.id) {
            if model.recipeRun != nil { workspace.navigation.checksPage = DiagnosticChecksPage.guided.rawValue }
        }
    }
}

private struct SSM4ServiceReferencesView: View {
    @Environment(SSM4ReferenceSource.self) private var source
    @Environment(DiagnosticWorkspace.self) private var workspace
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        if source.isLoading {
            ProgressView("Loading Diagnostic Data…")
        } else if let selection = source.selection, !selection.catalog.serviceProcedures.isEmpty {
            references(in: selection)
        } else if source.selection == nil {
            ContentUnavailableView {
                Label("No SSM4 data selected", systemImage: "folder")
            } description: {
                Text("Choose a local SSM4 source in Settings to browse vehicle-specific service references.")
            } actions: {
                Button("Open Diagnostic Data Settings…") {
                    workspace.settingsTab = .definitions
                    openSettings()
                }
            }
        } else {
            ContentUnavailableView("No service references for this profile", systemImage: "book")
        }
    }

    private func references(in selection: SSM4ReferenceSource.Selection) -> some View {
        let procedures = selection.catalog.serviceProcedures
        let route = workspace.navigation.procedure
        let blockIndex = route.flatMap { selection.index(for: $0.block) }
        let restored = procedures.first { $0.id == route?.id && $0.ecuIndex == blockIndex }
        let selected = restored ?? procedures[0]
        let filtered = restored != nil && route?.filterToBlock == true
        let visible = filtered ? procedures.filter { $0.ecuIndex == selected.ecuIndex } : procedures
        let blockIndices = Set(procedures.map(\.ecuIndex)).sorted()
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("Block", selection: Binding<Int?>(
                    get: { filtered ? selected.ecuIndex : nil },
                    set: { index in
                        let reference = index.flatMap { i in procedures.first { $0.ecuIndex == i } } ?? selected
                        workspace.selectProcedure(reference, in: selection, filterToBlock: index != nil)
                    }
                )) {
                    Text("All Blocks").tag(nil as Int?)
                    ForEach(blockIndices, id: \.self) { index in
                        let ecu = selection.catalog.ecus[index]
                        Text("\(ecu.system) · \(ecu.id)").tag(Optional(index))
                    }
                }
                .fixedSize()
                if visible.count > 1 {
                    Picker("Service reference", selection: Binding(
                        get: { selected.id },
                        set: { id in
                            if let procedure = visible.first(where: { $0.id == id }) {
                                workspace.selectProcedure(procedure, in: selection, filterToBlock: filtered)
                            }
                        }
                    )) {
                        ForEach(visible) { Text($0.title).tag($0.id) }
                    }
                }
            }
            SSM4ProcedureReferenceView(reference: selected, selection: selection)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: selection.id, initial: true) {
            if restored == nil { workspace.selectProcedure(selected, in: selection, filterToBlock: false) }
        }
    }
}
