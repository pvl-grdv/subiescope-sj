import SSMKit
import SwiftUI

@MainActor
@Observable
final class DiagnosticBlocksState {
    enum Page: String { case catalog, results, vehicle }

    private struct Connection {
        let session: OBDSession
        let generation: UInt64
        let sourceID: UUID

        @MainActor func isCurrent(in model: AppModel, source: SSM4ReferenceSource) -> Bool {
            model.connection.isConnected && generation == model.connectionGeneration &&
                session === model.obdSession && sourceID == source.selection?.id
        }
    }

    var page = Page.catalog
    var selectedECU: Int? = 0
    var selectedParameter: Int?
    var query = ""
    private(set) var results: [SSM4IdentificationTarget.ID: SSM4IdentificationResult] = [:]
    private(set) var message: String?
    private(set) var software: [Int: String] = [:]
    private(set) var readings: [String: String] = [:]
    private var scanTask: Task<Void, Never>?
    private var readTask: Task<Void, Never>?
    private var sourceID: UUID?
    private var generation: UInt64?
    private var hasOpened = false

    var isScanning: Bool { scanTask != nil }
    var isReading: Bool { readTask != nil }

    func open(workspace: DiagnosticWorkspace) {
        guard !hasOpened else { return }
        page = workspace.navigation.blocksPage.flatMap(Page.init(rawValue:))
            ?? (workspace.displayed == nil ? .catalog : .results)
        hasOpened = true
    }

    func synchronize(model: AppModel, source: SSM4ReferenceSource) {
        let newSourceID = source.selection?.id
        guard sourceID != newSourceID || generation != model.connectionGeneration else { return }
        if sourceID != newSourceID {
            selectedECU = source.selection?.catalog.ecus.indices.first
            selectedParameter = nil
            query = ""
            if let selection = source.selection, let block = model.diagnosticWorkspace.navigation.catalogBlock,
               let index = selection.index(for: block) {
                selectedECU = index
                model.diagnosticWorkspace.navigation.catalogBlock = selection.bookmark(for: selection.catalog.ecus[index])
            }
        }
        sourceID = newSourceID
        generation = model.connectionGeneration
        stop()
        results = [:]
        software = [:]
        readings = [:]
        message = nil
    }

    func stop() {
        scanTask?.cancel()
        readTask?.cancel()
    }

    func stopIdentification() {
        scanTask?.cancel()
    }

    func select(_ index: Int?, selection: SSM4ReferenceSource.Selection?, workspace: DiagnosticWorkspace) {
        selectedECU = index
        selectedParameter = nil
        query = ""
        if let index, let selection, selection.catalog.ecus.indices.contains(index) {
            workspace.navigation.catalogBlock = selection.bookmark(for: selection.catalog.ecus[index])
        } else {
            workspace.navigation.catalogBlock = nil
        }
    }

    func canRead(model: AppModel, source: SSM4ReferenceSource, workspace: DiagnosticWorkspace) -> Bool {
        connection(model: model, source: source, workspace: workspace) != nil
    }

    func hasCurrentResults(model: AppModel, source: SSM4ReferenceSource) -> Bool {
        model.connection.isConnected && generation == model.connectionGeneration && sourceID == source.selection?.id
    }

    func match(for index: Int, in catalog: SSM4ReferenceCatalog, model: AppModel, source: SSM4ReferenceSource)
        -> SSM4IdentificationTarget.Selection?
    {
        guard hasCurrentResults(model: model, source: source) else { return nil }
        return catalog.identificationTargets.lazy.compactMap { target -> SSM4IdentificationTarget.Selection? in
            guard case .identified(_, let selection?) = self.results[target.id],
                  selection.candidates.contains(index) else { return nil }
            return selection
        }.first
    }

    func softwareTarget(for index: Int, in catalog: SSM4ReferenceCatalog) -> SSM4IdentificationTarget? {
        catalog.identificationTargets.first { target in
            guard case .identified(_, let match?) = results[target.id] else { return false }
            return match.candidates == [index]
        }
    }

    func identify(_ catalog: SSM4ReferenceCatalog, model: AppModel, source: SSM4ReferenceSource,
                  workspace: DiagnosticWorkspace) {
        guard !isScanning, !isReading, let context = connection(model: model, source: source, workspace: workspace) else { return }
        synchronize(model: model, source: source)
        let targets = catalog.identificationTargets
        guard !targets.isEmpty else { return }
        results = [:]
        software = [:]
        readings = [:]
        message = nil
        page = .results
        scanTask = Task {
            defer { scanTask = nil }
            var supply = SSM4SupplyMonitor()
            do {
                for (index, target) in targets.enumerated() {
                    try Task.checkCancellation()
                    guard context.isCurrent(in: model, source: source), !model.isRecording, !workspace.isShowingSaved else { return }
                    message = "Checking route \(index + 1) of \(targets.count)…"
                    let volts = try await context.session.run { adapter in
                        guard let client = adapter as? DiagnosticOBDClient else { throw DiagnosticTransportError.disconnected }
                        return try client.identificationVoltage()
                    }
                    try Task.checkCancellation()
                    guard context.isCurrent(in: model, source: source), !model.isRecording, !workspace.isShowingSaved else { return }
                    try supply.check(volts)
                    let result = try await context.session.run { adapter in
                        guard let client = adapter as? DiagnosticOBDClient else { throw DiagnosticTransportError.disconnected }
                        return try client.identifySSM4(target)
                    }
                    guard context.isCurrent(in: model, source: source) else { return }
                    results[target.id] = result
                    let rows = targets.compactMap { item -> DiagnosticSnapshot.Row? in
                        guard let result = results[item.id] else { return nil }
                        return Self.resultRow(item, result: result, catalog: catalog)
                    }
                    workspace.record(.init(id: "ecu-identification", section: .modules, title: "Control Unit Identification",
                                           rows: rows, note: "Checked \(rows.count) of \(targets.count) routes."),
                                     model: model, source: source)
                    try Task.checkCancellation()
                }
                message = "Checked \(targets.count) routes."
            } catch is CancellationError {
                if context.isCurrent(in: model, source: source) { message = "Identification stopped." }
            } catch {
                guard context.isCurrent(in: model, source: source) else { return }
                message = error.localizedDescription
                model.handleNativeFault(error, session: context.session, generation: context.generation)
            }
        }
    }

    func readSoftware(_ target: SSM4IdentificationTarget, index: Int, ecu: SSM4ReferenceCatalog.ECU,
                      model: AppModel, source: SSM4ReferenceSource, workspace: DiagnosticWorkspace) {
        guard !isScanning, !isReading, hasCurrentResults(model: model, source: source),
              case .identified(_, let match?) = results[target.id], match.candidates == [index],
              let context = connection(model: model, source: source, workspace: workspace) else { return }
        message = nil
        readTask = Task {
            defer { readTask = nil }
            do {
                let info = try await validatedRead(context, model: model, source: source, workspace: workspace) { client in
                    try DiagnosticServices(client: client).readSSM4SoftwareInformation(endpoint: target.endpoint)
                }
                let value = info.text ?? Self.hex(info.reply.payload.dropFirst(3))
                software[index] = value
                workspace.record(.init(id: "software-\(ecu.id)", section: .modules,
                                       title: "\(ecu.system) · Software Information",
                                       capturedAt: info.reply.receivedAt,
                                       rows: [.init(label: "ECU \(ecu.id)", value: value,
                                                    detail: Self.hex(info.reply.payload))],
                                       block: .init(endpoint: target.endpoint, name: ecu.system)),
                                 model: model, source: source)
            } catch is CancellationError {
                return
            } catch {
                guard context.isCurrent(in: model, source: source) else { return }
                message = error.localizedDescription
                model.handleNativeFault(error, session: context.session, generation: context.generation)
            }
        }
    }

    func readParameter(_ read: SSM4FactoryRead, index: Int, ecu: SSM4ReferenceCatalog.ECU,
                       model: AppModel, source: SSM4ReferenceSource, workspace: DiagnosticWorkspace) {
        guard !isScanning, !isReading, hasCurrentResults(model: model, source: source),
              case .identified(_, let match?) = results[read.endpoint], match.candidates == [index],
              let context = connection(model: model, source: source, workspace: workspace) else { return }
        message = nil
        readTask = Task {
            defer { readTask = nil }
            do {
                let (reply, signal) = try await validatedRead(context, model: model, source: source, workspace: workspace) { client in
                    let reply = try client.request(read.definition.request, endpoint: read.endpoint, timeout: client.requestTimeout)
                    _ = try DiagnosticResponse.data(in: reply, endpoint: read.endpoint, requestService: 0x22,
                                                    positivePrefix: read.definition.responsePrefix)
                    let signal = try DiagnosticDefinitionDecoder.decode(response: reply.payload, from: reply.responseID,
                                                                        using: read.definition).first
                    return (reply, signal)
                }
                let value: String
                if let signal, let number = signal.value {
                    value = "\(number.formatted()) \(signal.unit)"
                } else {
                    value = "No value returned"
                }
                readings[read.id] = value
                workspace.record(.init(id: read.id, section: .modules, title: "\(ecu.system) · Parameter",
                                       capturedAt: reply.receivedAt,
                                       rows: [.init(label: read.definition.name, value: value, detail: Self.hex(reply.payload))],
                                       block: .init(endpoint: read.endpoint, name: ecu.system)),
                                 model: model, source: source)
            } catch is CancellationError {
                return
            } catch {
                guard context.isCurrent(in: model, source: source) else { return }
                message = error.localizedDescription
                model.handleNativeFault(error, session: context.session, generation: context.generation)
            }
        }
    }

    private func connection(model: AppModel, source: SSM4ReferenceSource, workspace: DiagnosticWorkspace) -> Connection? {
        guard !source.isLoading, !workspace.isShowingSaved, !model.isRecording, model.connection.isConnected,
              source.matchesVIN(model.obdInfo?.vin),
              let session = model.obdSession, let client = session.client as? DiagnosticOBDClient,
              client.transport is J2534DiagnosticTransport, client.endpoint.baudRate == 500_000,
              !client.endpoint.extendedID, let sourceID = source.selection?.id else { return nil }
        return Connection(session: session, generation: model.connectionGeneration, sourceID: sourceID)
    }

    private func validatedRead<T>(_ context: Connection, model: AppModel, source: SSM4ReferenceSource,
                                  workspace: DiagnosticWorkspace,
                                  _ operation: @escaping (DiagnosticOBDClient) throws -> T) async throws -> T {
        let voltage = try await context.session.run { adapter in
            guard let client = adapter as? DiagnosticOBDClient else { throw DiagnosticTransportError.disconnected }
            return try client.identificationVoltage()
        }
        var supply = SSM4SupplyMonitor()
        try supply.check(voltage)
        try Task.checkCancellation()
        guard context.isCurrent(in: model, source: source), !model.isRecording, !workspace.isShowingSaved else {
            throw CancellationError()
        }
        let result = try await context.session.run { adapter in
            guard let client = adapter as? DiagnosticOBDClient else { throw DiagnosticTransportError.disconnected }
            return try operation(client)
        }
        try Task.checkCancellation()
        guard context.isCurrent(in: model, source: source) else { throw CancellationError() }
        return result
    }

    static func resultRow(_ target: SSM4IdentificationTarget, result: SSM4IdentificationResult,
                          catalog: SSM4ReferenceCatalog) -> DiagnosticSnapshot.Row {
        let route = "\(address(target.endpoint.requestID)) → \(address(target.endpoint.responseID))"
        let names = Set(target.candidateIndices.map { catalog.ecus[$0].system }).sorted().joined(separator: " / ")
        let routeBlock = DiagnosticSnapshot.Block(endpoint: target.endpoint)
        switch result {
        case .identified(let bytes, let selection):
            let ssmID = hex(bytes)
            guard let selection else {
                return .init(label: names, value: "SSMID \(ssmID) · Tables unresolved", detail: route, block: routeBlock)
            }
            let ecu = catalog.ecus[selection.tableIndex]
            let match = selection.exactVariant ? "SSMID match" :
                (selection.candidates.count > 1 ? "Shared tables" : "Route match")
            let variants = selection.candidates.map { catalog.ecus[$0].id }.joined(separator: ", ")
            let block = selection.candidates.count == 1 ? DiagnosticSnapshot.Block(endpoint: target.endpoint, name: ecu.system) : routeBlock
            return .init(label: ecu.system, value: "SSMID \(ssmID) · \(match)", detail: "\(route) · ECU \(variants)", block: block)
        case .noReply:
            return .init(label: names, value: "No reply", detail: route, block: routeBlock)
        case .rejected(let code):
            return .init(label: names, value: "Rejected (0x\(String(format: "%02X", code)))", detail: route, block: routeBlock)
        }
    }

    static func address(_ value: UInt32?) -> String {
        value.map { String($0, radix: 16).uppercased() } ?? "—"
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
