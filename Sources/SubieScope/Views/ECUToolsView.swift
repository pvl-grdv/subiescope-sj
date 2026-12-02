import SSMKit
import SwiftUI
import UniformTypeIdentifiers

/// Explicit module reads share the session's serial queue and request budget with the logger.
/// Opening the sheet or importing a definition never sends a packet to the vehicle.
@MainActor
struct ECUToolsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var factoryRead: SSM4FactoryRead? = nil
    var preparedGeneration: UInt64? = nil
    @State private var confirmingFactoryRead = false
    @State private var factoryReadGeneration: UInt64?
    @State private var requestAddress = "7E0"
    @State private var responseAddress = "7E8"
    @State private var identifier = ""
    @State private var interval: Double = 1
    @State private var importing = false
    @State private var definition: DiagnosticCommandDefinition?
    @State private var candidateCatalog: DiagnosticCandidateCatalog?
    @State private var selectedCandidate: DiagnosticResearchCandidate?
    @State private var catalogErrorText: String?
    @State private var readings: [DiagnosticDecodedSignal] = []
    @State private var latestReply: DiagnosticReply?
    @State private var dtcReport: UDSTroubleCodeReport?
    @State private var errorText: String?
    @State private var readingCount = 0
    @State private var work: Task<Void, Never>?
    @State private var operationID = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("ECU Tools").font(.title2.bold())
                    Text("Read a selected module through OpenPort").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { stop(); dismiss() }.keyboardShortcut(.cancelAction)
            }.padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    GroupBox("Module address") {
                        HStack {
                            TextField("Request CAN ID (hex)", text: $requestAddress)
                            TextField("Reply CAN ID (hex)", text: $responseAddress)
                        }
                        .textFieldStyle(.roundedBorder)
                        .monospaced()
                        .disabled(work != nil || definition != nil || factoryRead != nil)
                        .padding(6)
                    }
                    if factoryRead != nil {
                        Text("Qualified factory channel from the North American 2017 Forester catalog.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Text("Use the request and reply addresses documented for your module. Reading an answer establishes communication; it does not establish that a formula matches this ECU.")
                            .font(.callout).foregroundStyle(.secondary)
                    }

                    if let candidateCatalog {
                        ForesterCandidatePicker(catalog: candidateCatalog,
                                                selectedID: selectedCandidate?.id,
                                                disabled: work != nil) { candidate in
                            do { try selectDefinition(candidate.definition, candidate: candidate) }
                            catch { errorText = error.localizedDescription }
                        }
                    } else if let catalogErrorText {
                        Text(catalogErrorText).font(.callout).foregroundStyle(.secondary)
                    }

                    GroupBox("Live data and identification") {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                TextField("Data identifier (hex)", text: $identifier)
                                    .textFieldStyle(.roundedBorder).monospaced()
                                    .disabled(work != nil || definition != nil || factoryRead != nil)
                                Button("Read Once") {
                                    if factoryRead != nil {
                                        factoryReadGeneration = model.connectionGeneration
                                        confirmingFactoryRead = true
                                    } else {
                                        start(repeating: false, codes: false)
                                    }
                                }
                                    .disabled(!canStart)
                                if work != nil {
                                    Button("Stop", role: .cancel) { stop() }
                                } else if factoryRead == nil {
                                    Button("Monitor") { start(repeating: true, codes: false) }
                                        .disabled(!canMonitor)
                                }
                            }
                            if factoryRead == nil {
                                Picker("Update interval", selection: $interval) {
                                    Text("0.5 seconds").tag(0.5)
                                    Text("1 second").tag(1.0)
                                    Text("2 seconds").tag(2.0)
                                }
                                .pickerStyle(.segmented)
                                .disabled(work != nil || selectedCandidate?.allowsMonitoring == false)
                                HStack {
                                    Button("Import Definition…") { importing = true }.disabled(work != nil)
                                    if definition != nil {
                                        Button("Remove Definition") {
                                            definition = nil; selectedCandidate = nil; clearResults()
                                        }
                                            .disabled(work != nil)
                                    }
                                }
                            }
                            if let definition {
                                DiagnosticDefinitionDetails(definition: definition, readOnceReason: readOnceReason)
                            }
                            if !readings.isEmpty {
                                ForEach(readings, id: \.signalID) { reading in
                                    LabeledContent(signalName(reading.signalID)) {
                                        if let label = reading.enumerationLabel {
                                            Text(label)
                                        } else if let value = reading.value {
                                            Text("\(value.formatted(.number.precision(.fractionLength(0...3)))) \(reading.unit)")
                                                .monospacedDigit()
                                        } else { Text("No reading").foregroundStyle(.secondary) }
                                    }
                                }
                            }
                        }.padding(6)
                    }
                    if factoryRead == nil {
                        GroupBox("Module trouble codes") {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text("UDS DTCs and their status bytes")
                                    Spacer()
                                    Button("Read Module Codes") { start(repeating: false, codes: true) }
                                        .disabled(work != nil || !isConnected || selectedEndpoint == nil)
                                }
                                if let report = dtcReport {
                                    Text("Status availability: \(hex([report.statusAvailabilityMask]))")
                                        .font(.caption).foregroundStyle(.secondary)
                                    if report.records.isEmpty { Text("No records returned for the requested status mask.") }
                                    ForEach(Array(report.records.enumerated()), id: \.offset) { _, code in
                                        LabeledContent(String(format: "%06X", code.code)) {
                                            Text(String(format: "Status %02X", code.status)).monospaced()
                                        }
                                    }
                                }
                            }.padding(6)
                        }
                    }
                    if let errorText {
                        Label(errorText, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange).textSelection(.enabled)
                    }
                    if let latestReply {
                        GroupBox("Last response") {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("\(latestReply.receivedAt.formatted(date: .omitted, time: .standard)) · \(readingCount) replies")
                                    .font(.caption).foregroundStyle(.secondary)
                                Text("\(String(latestReply.responseID, radix: 16).uppercased()): \(hex(latestReply.payload))")
                                    .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
                        }
                    }
                    if let journal = journalURL {
                        Button("Show Session Journal in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([journal])
                        }
                    }
                }.padding()
            }
        }
        .frame(minWidth: 620, idealWidth: 700, minHeight: 500, idealHeight: 680)
        .onDisappear { stop() }
        .onChange(of: model.connection.isConnected) { _, connected in if !connected { stop() } }
        .task {
            if let factoryRead {
                do { try selectDefinition(factoryRead.definition, candidate: nil) }
                catch { errorText = error.localizedDescription }
                return
            }
            guard candidateCatalog == nil, catalogErrorText == nil else { return }
            do { candidateCatalog = try DiagnosticCandidateCatalog.bundledForester() }
            catch { catalogErrorText = error.localizedDescription }
        }
        .confirmationDialog("Read this factory parameter?", isPresented: $confirmingFactoryRead, titleVisibility: .visible) {
            Button("Read Once") {
                guard factoryReadGeneration == model.connectionGeneration else { return }
                start(repeating: false, codes: false)
            }
        } message: {
            Text("This requests one reading from the identified control unit in this session.")
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let granted = url.startAccessingSecurityScopedResource()
                defer { if granted { url.stopAccessingSecurityScopedResource() } }
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                guard ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= 1_048_576 else {
                    throw DiagnosticTransportError.invalidRequest("The definition file exceeds 1 MB.")
                }
                let loaded = try JSONDecoder().decode(DiagnosticCommandDefinition.self, from: Data(contentsOf: url))
                try selectDefinition(loaded, candidate: nil)
            } catch { errorText = error.localizedDescription }
        }
    }

    private var isConnected: Bool {
        guard model.connection.isConnected, let client = model.obdSession?.client as? DiagnosticOBDClient else { return false }
        guard let factoryRead else { return true }
        return preparedGeneration == model.connectionGeneration
            && client.transport is J2534DiagnosticTransport
            && client.endpoint.baudRate == factoryRead.endpoint.baudRate
            && client.endpoint.extendedID == factoryRead.endpoint.extendedID
    }
    private var canStart: Bool {
        work == nil && isConnected && selectedEndpoint != nil && UInt16(identifier, radix: 16) != nil
    }
    private var canMonitor: Bool { canStart && selectedCandidate?.allowsMonitoring != false }
    private var readOnceReason: String? {
        if factoryRead != nil { return "This factory channel is available for a single read while vehicle validation is pending." }
        if selectedCandidate?.allowsMonitoring == false { return "Sensor identifiers use Read Once." }
        return nil
    }
    private var selectedEndpoint: DiagnosticEndpoint? {
        guard let tx = UInt32(requestAddress, radix: 16), let rx = UInt32(responseAddress, radix: 16),
              let client = model.obdSession?.client as? DiagnosticOBDClient else { return nil }
        let endpoint = DiagnosticEndpoint(requestID: tx, responseID: rx,
            baudRate: client.endpoint.baudRate, extendedID: client.endpoint.extendedID)
        do { try endpoint.validate(); return endpoint }
        catch { return nil }
    }
    private var journalURL: URL? {
        ((model.obdSession?.client as? DiagnosticOBDClient)?.transport as? J2534DiagnosticTransport)?.journalURL
    }
    private func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02X", $0) }.joined(separator: " ") }
    private func signalName(_ id: String) -> String { definition?.signals.first { $0.id == id }?.name ?? id }

    /// Selection is local state only. All vehicle I/O remains in start().
    private func selectDefinition(_ loaded: DiagnosticCommandDefinition,
                                  candidate: DiagnosticResearchCandidate?) throws {
        guard work == nil else { return }
        let route = (model.obdSession?.client as? DiagnosticOBDClient)?.endpoint ?? .engine
        let endpoint = try loaded.mode22ReadEndpoint(baudRate: route.baudRate, extendedID: route.extendedID)
        requestAddress = String(endpoint.requestID, radix: 16).uppercased()
        responseAddress = String(endpoint.responseID, radix: 16).uppercased()
        identifier = hex(Array(loaded.request.dropFirst())).replacingOccurrences(of: " ", with: "")
        definition = loaded
        selectedCandidate = candidate
        clearResults()
    }

    private func clearResults() {
        readings = []; latestReply = nil; dtcReport = nil; errorText = nil; readingCount = 0
    }

    private func start(repeating: Bool, codes: Bool) {
        guard work == nil, isConnected, let session = model.obdSession,
              session.client is DiagnosticOBDClient else { return }
        guard !repeating || selectedCandidate?.allowsMonitoring != false else { return }
        guard let endpoint = selectedEndpoint,
              codes || UInt16(identifier, radix: 16) != nil else {
            errorText = "Enter valid hexadecimal addresses and a data identifier."
            return
        }
        if let factoryRead {
            guard !codes, !repeating, endpoint == factoryRead.endpoint,
                  definition == factoryRead.definition else { return }
        }
        let did = UInt16(identifier, radix: 16) ?? 0
        let generation = model.connectionGeneration
        let snapshotContext = codes ? model.diagnosticWorkspace.context(model: model, source: model.ssm4Source) : nil
        let imported = definition
        let delay = interval
        let id = UUID()
        operationID = id
        errorText = nil
        if !repeating { readingCount = 0 }
        work = Task {
            defer { if operationID == id { work = nil } }
            repeat {
                guard !Task.isCancelled, model.obdSession === session, model.connection.isConnected else { return }
                do {
                    if codes {
                        let report = try await session.run { adapter in
                            guard let native = adapter as? DiagnosticOBDClient else { throw DiagnosticTransportError.disconnected }
                            return try DiagnosticServices(client: native).readDTCs(endpoint: endpoint)
                        }
                        guard !Task.isCancelled, model.obdSession === session else { return }
                        dtcReport = report; latestReply = report.reply; readings = []
                        if let snapshotContext {
                            model.diagnosticWorkspace.record(.moduleCodes(report, endpoint: endpoint),
                                                             context: snapshotContext)
                        }
                    } else {
                        let reply = try await session.run { adapter in
                            guard let native = adapter as? DiagnosticOBDClient else { throw DiagnosticTransportError.disconnected }
                            return try DiagnosticServices(client: native).readDID(did, endpoint: endpoint)
                        }
                        guard !Task.isCancelled, model.obdSession === session else { return }
                        latestReply = reply
                        if let imported {
                            readings = try DiagnosticDefinitionDecoder.decode(response: reply.payload,
                                from: reply.responseID, using: imported)
                        } else { readings = [] }
                    }
                    readingCount += 1
                } catch {
                    guard model.obdSession === session else { return }
                    if !Task.isCancelled {
                        errorText = error.localizedDescription
                        if let snapshotContext, let failure = error as? DiagnosticTransportError {
                            model.diagnosticWorkspace.record(.moduleCodeFailure(failure, endpoint: endpoint),
                                                             context: snapshotContext)
                        }
                    }
                    model.handleNativeFault(error, session: session, generation: generation)
                    return
                }
                if repeating {
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                }
            } while repeating
        }
    }

    private func stop() {
        work?.cancel()
        // Keep the task until its bounded request finishes; Stop cannot launch a second request.
    }
}

/// The group selector changes the available choices, not the active definition.
/// A definition changes only when the user chooses an item in the second picker.
private struct ForesterCandidatePicker: View {
    let catalog: DiagnosticCandidateCatalog
    let selectedID: String?
    let disabled: Bool
    let onSelect: (DiagnosticResearchCandidate) -> Void
    @State private var group: DiagnosticCandidateGroup = .cvtAWD

    var body: some View {
        GroupBox(catalog.name) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Community definitions for explicit investigation. Compatibility with your ECU and model year is unverified.")
                    .font(.callout).foregroundStyle(.secondary)
                Picker("Module group", selection: $group) {
                    ForEach(DiagnosticCandidateGroup.allCases) { group in
                        Text(group.title).tag(group)
                    }
                }.pickerStyle(.segmented)
                Picker("Definition", selection: selection) {
                    Text("Choose a definition…").tag("").disabled(true)
                    ForEach(catalog.entries(in: group)) { candidate in
                        Text(candidate.definition.name).tag(candidate.id)
                    }
                }
                Text("Choosing a definition fills the fields below. Use Read Once to request a value.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(6)
            .disabled(disabled)
        }
    }

    private var selection: Binding<String> {
        Binding(get: {
            catalog.entries(in: group).contains { $0.id == selectedID } ? (selectedID ?? "") : ""
        }, set: { id in
            if let candidate = catalog.entries(in: group).first(where: { $0.id == id }) {
                onSelect(candidate)
            }
        })
    }
}

private struct DiagnosticDefinitionDetails: View {
    let definition: DiagnosticCommandDefinition
    let readOnceReason: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(definition.name).font(.headline)
            Label("Formula not matched to the connected ECU", systemImage: "questionmark.circle")
                .foregroundStyle(.secondary)
            Text("Source status: \(definition.verification.status.rawValue). Source evidence remains separate from live communication.")
                .font(.caption).foregroundStyle(.secondary)
            if let source = definition.provenance.first {
                HStack {
                    if let url = URL(string: source.sourceURL), ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
                        Link("Definition source", destination: url)
                    }
                    Text(source.license).foregroundStyle(.secondary)
                }.font(.caption)
                if let revision = source.revision {
                    Text("Revision: \(revision)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary).textSelection(.enabled)
                }
                Text(source.attribution).font(.caption).foregroundStyle(.secondary)
            }
            if let readOnceReason {
                Text(readOnceReason)
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}
