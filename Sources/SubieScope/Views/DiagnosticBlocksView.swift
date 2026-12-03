import SSMKit
import SwiftUI

struct DiagnosticBlocksView: View {
    @Environment(AppModel.self) private var model
    @Environment(SSM4ReferenceSource.self) private var source
    @Environment(DiagnosticWorkspace.self) private var workspace
    @Environment(\.locale) private var locale
    @Environment(\.openSettings) private var openSettings

    let state: DiagnosticBlocksState
    @State private var factoryRead: SSM4FactoryRead?
    @State private var preparedGeneration: UInt64?

    private var selection: SSM4ReferenceSource.Selection? { source.selection }
    private var catalog: SSM4ReferenceCatalog? { selection?.catalog }
    private var canRead: Bool { state.canRead(model: model, source: source, workspace: workspace) }

    var body: some View {
        @Bindable var state = state
        VStack(alignment: .leading, spacing: 12) {
            if state.page != .results || !showsOfflineResults {
                header
            }
            Picker("Section", selection: $state.page) {
                Text("Catalog").tag(DiagnosticBlocksState.Page.catalog)
                Text(showsOfflineResults ? "Results" : "Identification").tag(DiagnosticBlocksState.Page.results)
                Text("Vehicle Information").tag(DiagnosticBlocksState.Page.vehicle)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 390)

            switch state.page {
            case .catalog: catalogBody.searchable(text: $state.query, prompt: "Search parameters by name or identifier")
            case .results: resultsBody
            case .vehicle: ECUInfoView()
            }
        }
        .padding(14)
        .task {
            workspace.restore()
            state.open(workspace: workspace)
            await source.restore()
            synchronize()
        }
        .onChange(of: state.page) { workspace.navigation.blocksPage = state.page.rawValue }
        .onChange(of: selection?.id) {
            factoryRead = nil
            synchronize()
        }
        .onChange(of: model.connection) {
            factoryRead = nil
            synchronize()
        }
        .onChange(of: workspace.isShowingSaved) {
            if workspace.isShowingSaved {
                state.stop()
                state.page = .results
            }
        }
        .onDisappear { state.stop() }
        .sheet(item: $factoryRead) { read in
            ECUToolsView(factoryRead: read, preparedGeneration: preparedGeneration)
                .environment(model)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                if let profile = selection?.profile {
                    Text("\(profile.title) · \(profile.region)").font(.headline)
                } else if let catalog {
                    Text(catalog.profile).font(.headline)
                }
                if source.isLoading { ProgressView().controlSize(.small) }
                Spacer()
                if let installation = selection?.installation {
                    profileMenu(installation)
                }
                if state.isScanning {
                    Button("Stop Identification") { state.stopIdentification() }
                } else if let catalog, selection?.installation != nil, !catalog.identificationTargets.isEmpty {
                    Button("Identify ECUs", systemImage: "car.connected.to.line.below") {
                        state.identify(catalog, model: model, source: source, workspace: workspace)
                    }
                    .disabled(!canRead || state.isReading)
                }
            }
            if let message = source.message {
                Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            } else if let message = state.message {
                Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            } else if catalog != nil {
                Text(connectionHelp).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var connectionHelp: String {
        if workspace.isShowingSaved { return "Viewing a saved snapshot." }
        if selection?.installation == nil { return "Imported catalog · Reference information only." }
        if !model.connection.isConnected { return "Offline catalog. Connect with OpenPort 2.0 for live identification." }
        if model.mode != .obd || model.selectedAdapterID != AppModel.nativeOpenPortID {
            return "The factory catalog is available. Select OpenPort 2.0 for live identification."
        }
        if !source.matchesVIN(model.obdInfo?.vin) { return "Check the vehicle profile against the connected vehicle." }
        if !canRead { return "Live identification is currently unavailable." }
        return "Identify the installed control units, or browse the factory catalog."
    }

    @ViewBuilder private var catalogBody: some View {
        if let catalog, !catalog.ecus.isEmpty {
            catalogSplit(catalog)
        } else if catalog != nil {
            ContentUnavailableView("No Catalog Modules", systemImage: "cpu",
                                   description: Text("This vehicle profile does not list control unit variants."))
        } else if source.isLoading {
            ProgressView("Loading Diagnostic Data…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label("Choose Diagnostic Data", systemImage: "book.closed")
            } description: {
                Text("Open a local SSM4 XML database or an exported catalog to browse control units offline.")
            } actions: {
                Button("Choose Data…") {
                    workspace.settingsTab = .definitions
                    openSettings()
                }
            }
        }
    }

    private func catalogSplit(_ catalog: SSM4ReferenceCatalog) -> some View {
        HSplitView {
            List(selection: Binding(get: { state.selectedECU },
                                    set: { state.select($0, selection: selection, workspace: workspace) })) {
                Section("Catalog Variants") {
                    ForEach(catalog.ecus.indices, id: \.self) { index in
                        let ecu = catalog.ecus[index]
                        VStack(alignment: .leading, spacing: 2) {
                            Text(ecu.system)
                            Text("ECU \(ecu.id)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                        .tag(index)
                    }
                }
            }
            .listStyle(.inset)
            .frame(minWidth: 155, idealWidth: 205, maxWidth: 300)

            if let index = state.selectedECU, catalog.ecus.indices.contains(index) {
                ecuDetail(catalog.ecus[index], at: index, in: catalog)
                    .padding(.leading, 12)
                    .frame(minWidth: 370, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ContentUnavailableView("Select a Control Unit", systemImage: "cpu")
                    .frame(minWidth: 370, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func ecuDetail(_ ecu: SSM4ReferenceCatalog.ECU, at index: Int,
                           in catalog: SSM4ReferenceCatalog) -> some View {
        let match = workspace.isShowingSaved ? nil : state.match(for: index, in: catalog, model: model, source: source)
        let codeBlockIndex = selection.flatMap { $0.index(for: $0.bookmark(for: ecu)) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(ecu.system).font(.title2)
                Spacer()
                Button("Find Trouble Codes") {
                    guard let selection else { return }
                    workspace.selectCodeBlock(index, in: selection)
                    workspace.showCodeCatalog = true
                    model.section = .diagnostics
                }
                .disabled(ecu.dtc.isEmpty || codeBlockIndex != index)
                .help(ecu.dtc.isEmpty ? "No trouble code definitions for this block." : "Look up trouble codes for this variant.")
            }
            matchLabel(match, catalog: catalog)
            if ecu.id == "12536" {
                Button(locale.language.languageCode?.identifier == "ru" ? "Проверить заводской режим" : "Check Factory Mode",
                       systemImage: "antenna.radiowaves.left.and.right") {
                    workspace.navigation.checksPage = DiagnosticChecksPage.telematics.rawValue
                    model.section = .recipes
                }
                .disabled(state.isScanning || state.isReading || model.recipeRun?.isRunning == true)
            }
            if let selection {
                ForEach(catalog.serviceProcedures.filter { $0.ecuIndex == index }) { procedure in
                    Button(procedure.title, systemImage: "checklist") {
                        guard source.selection?.id == selection.id, !workspace.isShowingSaved else { return }
                        workspace.selectProcedure(procedure, in: selection, filterToBlock: true)
                        model.section = .recipes
                    }
                    .disabled(source.isLoading || model.recipeRun?.isRunning == true)
                }
            }
            if match?.candidates == [index], let target = state.softwareTarget(for: index, in: catalog) {
                HStack {
                    Button("Read Software Information") {
                        state.readSoftware(target, index: index, ecu: ecu, model: model, source: source, workspace: workspace)
                    }
                    .disabled(!canRead || state.isScanning || state.isReading)
                    if let information = state.software[index] {
                        Text(information).textSelection(.enabled)
                    }
                }
            }
            routeDetails(ecu)
            parameters(ecu, at: index, in: catalog, confirmed: match?.candidates == [index])
        }
    }

    @ViewBuilder private func matchLabel(_ match: SSM4IdentificationTarget.Selection?,
                                         catalog: SSM4ReferenceCatalog) -> some View {
        if let match {
            let variants = match.candidates.map { catalog.ecus[$0].id }.joined(separator: ", ")
            let evidence = match.exactVariant ? "SSMID match" :
                (match.candidates.count > 1 ? "Shared tables" : "Diagnostic route match")
            Text("\(evidence) · ECU \(variants)").font(.caption).foregroundStyle(.secondary)
        } else {
            Text("Factory catalog information").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func parameters(_ ecu: SSM4ReferenceCatalog.ECU, at index: Int,
                            in catalog: SSM4ReferenceCatalog, confirmed: Bool) -> some View {
        @Bindable var state = state
        let rows = ecu.dtm.enumerated().compactMap { offset, parameter -> ParameterRow? in
            let fields = [parameter.label, parameter.channelID, parameter.pid, parameter.unit]
            guard state.query.isEmpty || fields.contains(where: { $0.localizedCaseInsensitiveContains(state.query) })
            else { return nil }
            return ParameterRow(id: offset, value: parameter)
        }
        return VStack(alignment: .leading, spacing: 7) {
            Table(rows, selection: $state.selectedParameter) {
                TableColumn("Channel", value: \.value.channelID).width(58)
                TableColumn("ID", value: \.value.pid).width(72)
                TableColumn("Parameter", value: \.value.label)
                TableColumn("Unit", value: \.value.unit).width(48)
            }
            .frame(minHeight: 170)
            .overlay {
                if rows.isEmpty {
                    Text(ecu.dtm.isEmpty ? "No parameter definitions for this variant" : "No matching parameters")
                        .foregroundStyle(.secondary)
                }
            }
            if let selected = state.selectedParameter,
               let parameter = rows.first(where: { $0.id == selected })?.value {
                parameterDetails(parameter, in: ecu, index: index, catalog: catalog, confirmed: confirmed)
            }
        }
    }

    private func parameterDetails(_ parameter: SSM4ReferenceCatalog.Parameter, in ecu: SSM4ReferenceCatalog.ECU,
                                  index: Int, catalog: SSM4ReferenceCatalog, confirmed: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            let fields = ["BytePos", "ByteLength", "BitPos", "BitSize", "ConvMethod", "LsbMul", "LsbDiv", "Offset"]
            let details = fields.compactMap { field in parameter.attributes?[field].map { "\(field) \($0)" } }
            if !details.isEmpty || !(parameter.conditions ?? []).isEmpty {
                DisclosureGroup("Parameter Layout and Conditions") {
                    VStack(alignment: .leading, spacing: 3) {
                        if !details.isEmpty { Text(details.joined(separator: " · ")) }
                        ForEach(Array((parameter.conditions ?? []).enumerated()), id: \.offset) { _, condition in
                            Text(description(of: condition.attributes))
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            if let read = catalog.factoryRead(for: ecu, parameter: parameter) {
                factoryActions(read, ecu: ecu, index: index, confirmed: confirmed)
            }
        }
    }

    private func factoryActions(_ read: SSM4FactoryRead, ecu: SSM4ReferenceCatalog.ECU,
                                index: Int, confirmed: Bool) -> some View {
        let ready = confirmed && canRead && !state.isScanning && !state.isReading
        let isRegistered = model.ssm4LoggerReads[read.id] != nil
        let added = isRegistered && model.loggedIDs.contains(read.id)
        let onDashboard = isRegistered && model.dashboardIDs.contains(read.id)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button("Read Once") {
                    state.readParameter(read, index: index, ecu: ecu, model: model, source: source, workspace: workspace)
                }
                .disabled(!ready)
                Button(added ? "In Logger" : "Add to Logger", systemImage: added ? "checkmark" : "plus") {
                    model.addSSM4LoggerRead(read)
                }
                .disabled(!ready || added)
            }
            HStack {
                Button(onDashboard ? "On Dashboard" : "Add to Dashboard",
                       systemImage: onDashboard ? "checkmark" : "gauge.with.dots.needle.33percent") {
                    model.addSSM4DashboardRead(read)
                }
                .accessibilityIdentifier("ssm4.add-to-dashboard")
                .disabled(!ready || onDashboard)
                Button("ECU Tools…") {
                    preparedGeneration = ready ? model.connectionGeneration : nil
                    factoryRead = read
                }
                    .disabled(workspace.isShowingSaved || state.isScanning || state.isReading ||
                              (model.connection.isConnected && !ready))
                if state.isReading { ProgressView().controlSize(.small) }
                if let value = state.readings[read.id] { Text(value).textSelection(.enabled) }
            }
            if !confirmed && !workspace.isShowingSaved {
                Text("Identify this control unit in the current session to read the parameter or add it to the Logger or Dashboard.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var showsOfflineResults: Bool {
        !model.connection.isConnected && workspace.displayed != nil
    }

    @ViewBuilder private var resultsBody: some View {
        if showsOfflineResults, let snapshot = workspace.displayed {
            DiagnosticSnapshotResultsView(snapshot: snapshot)
        } else {
            identificationResults
        }
    }

    private var identificationResults: some View {
        let showCurrent = !workspace.isShowingSaved && state.hasCurrentResults(model: model, source: source) &&
            !state.results.isEmpty
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if showCurrent, let catalog {
                    GroupBox("Control Unit Identification") {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(catalog.identificationTargets) { target in
                                if let result = state.results[target.id] {
                                    identificationRow(target, result: result, catalog: catalog)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                DiagnosticReportsView(snapshot: workspace.displayed, section: .modules,
                                      excluding: showCurrent ? ["ecu-identification"] : [],
                                      showsEmptyState: !showCurrent)
            }
            .padding(2)
        }
    }

    private func identificationRow(_ target: SSM4IdentificationTarget, result: SSM4IdentificationResult,
                                   catalog: SSM4ReferenceCatalog) -> some View {
        let row = DiagnosticBlocksState.resultRow(target, result: result, catalog: catalog)
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.label)
                if let detail = row.detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Spacer()
            Text(row.value).textSelection(.enabled)
            if case .identified(_, let match?) = result {
                Button("Show Parameters") {
                    state.select(match.tableIndex, selection: selection, workspace: workspace)
                    state.page = .catalog
                }
            }
        }
    }

    private func profileMenu(_ installation: SSM4Installation) -> some View {
        let regions = Dictionary(grouping: installation.profiles, by: \.region)
        let matches = model.obdInfo?.vin.map { installation.profiles(matchingVIN: $0) } ?? []
        return Menu("Vehicle Profile", systemImage: "car") {
            if model.obdInfo?.vin != nil {
                Menu("Connected VIN Matches") {
                    if matches.isEmpty { Text("No matching profiles") }
                    ForEach(matches) { profile in profileButton(profile, showRegion: true) }
                }
                Divider()
            }
            ForEach(regions.keys.sorted(), id: \.self) { region in
                Menu(region) {
                    ForEach(regions[region] ?? []) { profile in profileButton(profile) }
                }
            }
        }
        .disabled(source.isLoading || state.isScanning || state.isReading)
    }

    private func profileButton(_ profile: SSM4Installation.Profile, showRegion: Bool = false) -> some View {
        let title = showRegion ? "\(profile.region) · \(profile.title)" : profile.title
        return Button {
            Task { await source.selectProfile(profile) }
        } label: {
            if selection?.profile?.id == profile.id {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    @ViewBuilder private func routeDetails(_ ecu: SSM4ReferenceCatalog.ECU) -> some View {
        if ecu.route != nil || !(ecu.sourceTables ?? [:]).isEmpty || !ecu.conditions.isEmpty {
            DisclosureGroup("Factory Route, Sources and Conditions") {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        if let route = ecu.route {
                            Text("\(DiagnosticBlocksState.address(route.requestID)) → \(DiagnosticBlocksState.address(route.responseID))")
                                .monospacedDigit()
                            if let rate = route.bitRate { Text("\(rate.formatted()) bit/s") }
                            if route.usesAdditionalAddressByte {
                                Text("ISO-TP address byte \(DiagnosticBlocksState.address(route.additionalAddress))")
                            }
                            Text("Component \(route.componentID) · \(route.handler ?? "—") · Parameter \(route.parameterID ?? "—")")
                        }
                        ForEach((ecu.sourceTables ?? [:]).sorted(by: { $0.key < $1.key }), id: \.key) { entry in
                            Text("\(entry.key) · \(entry.value)")
                        }
                        ForEach(Array(ecu.conditions.enumerated()), id: \.offset) { _, condition in
                            Text(([condition.replacementID].compactMap { $0 } + [description(of: condition.attributes)])
                                .joined(separator: " · "))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 110)
            }
            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private func synchronize() {
        factoryRead = nil
        state.synchronize(model: model, source: source)
    }

    private func description(of fields: [String: String]) -> String {
        fields.sorted(by: { $0.key < $1.key }).map { "\($0.key) \($0.value)" }.joined(separator: " · ")
    }

    private struct ParameterRow: Identifiable {
        let id: Int
        let value: SSM4ReferenceCatalog.Parameter
    }
}
