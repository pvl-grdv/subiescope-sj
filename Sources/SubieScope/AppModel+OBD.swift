import Foundation
import SSMKit

/// The OBD-II side of the app model: native OpenPort packets or an ELM-compatible adapter.
extension AppModel {
    static let demoOBDID = "demo-obd"
    static let nativeOpenPortID = OBDAdapterLink.openPort.id
    static let nativeOpenPortLabel = "OpenPort 2.0"
    static let passiveOpenPortID = "openport-native-passive-forester-sj"
    var selectedForesterProfile: PassiveCANProfile? {
        guard mode == .obd, selectedAdapterID == Self.nativeOpenPortID, passiveCANProfile != .standardOBD else { return nil }
        return passiveCANProfile
    }

    /// Resolves an automatic gauge against the chosen vehicle. Explicit factory reads keep their own identity.
    func broadcastChannel(for id: String) -> PassiveCANChannel? {
        guard let profile = activePassiveProfile ?? selectedForesterProfile else { return nil }
        let alias: PassiveCANChannel?
        switch id {
        case OBDParameters.id(forPID: 0x0C): alias = .rpm
        case OBDParameters.id(forPID: 0x05): alias = .coolant
        case OBDParameters.id(forPID: 0x5C): alias = .oil
        default: alias = nil
        }
        return profile.channels.first { $0.id == id || $0 == alias }
    }

    static var nativeOpenPortAvailable: Bool {
        #if os(macOS)
        return true
        #else
        return false
        #endif
    }

    // MARK: Switching mode

    /// Changes between the SSM cable and the OBD-II adapter. Each mode remembers its own gauges.
    func setMode(_ new: ConnectionMode, scan: Bool = true) {
        guard new != mode else { return }
        if isRecording { stopRecording() }
        dismissRecipe()
        disconnect()
        closePlayback()
        suppressPersist = true
        mode = new
        restoreSelection()
        suppressPersist = false
        applyParameters()
        applyDefaultSelection()
        resetLive()
        currentCodes = []
        memorizedCodes = []
        codeReadState = .idle
        clearState = nil
        connection = .disconnected
        if new == .obd {
            if scan && selectedAdapterKind == .bluetooth { startBLEScan() }
        } else {
            bleScanner.stop()
            if definitions == nil { Task { await downloadDefinitions() } }
        }
    }

    /// From the "which one do I need" sheet: remembers the choice, even when it is the mode already active.
    func chooseMode(_ new: ConnectionMode) {
        applyChosenMode(new, scan: true)
        showModeChooser = false
        if new == .ssm && !UserDefaults.standard.bool(forKey: "cableSetupSeen") {
            Task {
                try? await Task.sleep(for: .milliseconds(500))
                showCableSetup = true
            }
        }
    }

    /// Remembers the mode as a deliberate choice. The wizard passes `scan: false`: it explains
    /// the Bluetooth permission first and starts the scan itself.
    func applyChosenMode(_ new: ConnectionMode, scan: Bool = false) {
        UserDefaults.standard.set(new.rawValue, forKey: "connectionMode")
        setMode(new, scan: scan)
    }

    func finishSetupWizard() {
        UserDefaults.standard.set(true, forKey: "setupWizardDone")
        UserDefaults.standard.set(true, forKey: "cableSetupSeen")
        showWizard = false
        if mode == .obd && selectedAdapterKind == .bluetooth && bleStatus == .idle { startBLEScan() }
    }

    // MARK: Bluetooth adapters

    func startBLEScan() {
        bleScanner.onChange = { [weak self] status, list in
            Task { @MainActor in self?.bleScanChanged(status, list) }
        }
        bleScanner.start()
    }

    func restartBLEScan() {
        bleScanner.stop()
        bleAdapters = []
        startBLEScan()
    }

    private func bleScanChanged(_ status: BLEStatus, _ list: [BLEAdapter]) {
        bleStatus = status
        bleAdapters = list
        // An adapter stops advertising while connected, so it drops out of the list. Remember its name.
        for adapter in list { rememberedAdapterNames[adapter.id] = adapter.name }
        if let id = selectedAdapterID, let name = rememberedAdapterNames[id] { UserDefaults.standard.set(name, forKey: "selectedAdapterName") }
        // Pick the adapter automatically when there is one obvious choice. A USB or Wi-Fi adapter was
        // chosen on purpose, so it stays.
        let known = Set(list.map(\.id) + [Self.demoOBDID])
        if selectedAdapterID == nil || (selectedAdapterKind == .bluetooth && !known.contains(selectedAdapterID!)
                                        && !connection.isConnected && connection != .connecting),
           let first = list.first(where: \.looksLikeOBD) {
            selectedAdapterID = first.id
        }
    }

    // MARK: USB and Wi-Fi adapters (experimental)

    enum AdapterKind { case bluetooth, usb, wifi, openPort }

    /// How the selected adapter is reached. Nothing for the demo car, or when none is selected.
    var selectedLink: OBDAdapterLink? {
        guard let id = selectedAdapterID, id != Self.demoOBDID else { return nil }
        return OBDAdapterLink(id: id)
    }

    var selectedAdapterKind: AdapterKind {
        switch selectedLink {
        case .openPort: return .openPort
        case .serial: return .usb
        case .network: return .wifi
        case .bluetooth, nil: return .bluetooth
        }
    }

    /// "Bluetooth adapter", "USB adapter" or "Wi-Fi adapter".
    var adapterKindLabel: String {
        switch selectedAdapterKind {
        case .openPort: return Self.nativeOpenPortLabel
        case .bluetooth: return "Bluetooth adapter"
        case .usb: return "USB adapter"
        case .wifi: return "Wi-Fi adapter"
        }
    }

    /// The Wi-Fi adapter at the typed address, as an adapter to select.
    var wifiAdapterID: String { OBDAdapterLink.network(address: wifiAddress).id }
    var wifiAdapterLabel: String { "Wi-Fi adapter (\(OBDAdapterLink.network(address: wifiAddress).address))" }

    /// Every adapter the lists offer right now. A saved one that is missing here is out of range or unplugged.
    var listedAdapterIDs: Set<String> {
        Set(bleAdapters.map(\.id) + elmSerialPorts.map(Self.usbAdapterID) + [wifiAdapterID, Self.demoOBDID]
            + (Self.nativeOpenPortAvailable ? [Self.nativeOpenPortID] : []))
    }

    /// OpenPort speaks its own protocol; it must not be opened as an ELM serial adapter.
    var elmSerialPorts: [SerialPortInfo] { ports.filter { !$0.isOpenPort } }

    static func usbAdapterID(_ port: SerialPortInfo) -> String { OBDAdapterLink.serial(path: port.path).id }

    /// A serial port as an adapter choice. A paired Bluetooth Classic adapter is a serial port too, without USB.
    static func usbAdapterLabel(_ port: SerialPortInfo) -> String {
        "\(port.isUSB ? "USB" : "Serial port"): \(port.displayName)"
    }

    var selectedAdapterLabel: String {
        if selectedAdapterID == Self.demoOBDID { return "Demo OBD-II car (simulated)" }
        switch selectedLink {
        case .openPort:
            return Self.nativeOpenPortLabel
        case .serial(let path):
            if let port = ports.first(where: { $0.path == path }) { return Self.usbAdapterLabel(port) }
            let name = (path as NSString).lastPathComponent
            return connection.isConnected ? "USB: \(name)" : "USB: \(name) (not plugged in)"
        case .network:
            return wifiAdapterLabel
        case .bluetooth, nil:
            break
        }
        if let adapter = bleAdapters.first(where: { $0.id == selectedAdapterID }) { return adapter.name }
        if let id = selectedAdapterID {
            // Connected adapters stop advertising, so they are not in the scan list: use the name we saw earlier.
            if let name = rememberedAdapterNames[id] ?? UserDefaults.standard.string(forKey: "selectedAdapterName") {
                return connection.isConnected ? name : "\(name) (not in range)"
            }
            return "Saved adapter (not in range)"
        }
        return "No adapter found"
    }

    // MARK: Connecting

    func connectOBD() async {
        guard connection != .connecting else { return }
        guard let id = selectedAdapterID else {
            connection = .failed("No adapter selected. Plug the adapter into the car, turn the ignition ON, and pick it from the list.")
            return
        }
        disconnect()
        let generation = connectionGeneration
        playback?.pause()
        connection = .connecting
        pollError = nil
        var connectingSession: OBDSession?
        do {
            isDemo = id == Self.demoOBDID
            if let profile = selectedForesterProfile {
                try verifySingleOpenPort()
                try await startForesterDashboard(profile: profile, generation: generation)
                return
            }
            let client: any OBDClient
            if isDemo {
                let simulator = SimulatedELM()
                simulator.enableDemoExtended()
                simulator.world.setFault(demoFault)
                simulatedELM = simulator
                client = ELM327(channel: simulator)
                log("Starting the simulated OBD-II adapter")
            } else {
                switch OBDAdapterLink(id: id) {
                case .openPort:
                    try verifySingleOpenPort()
                    log("Opening native OpenPort CAN: engine ECU, 500 kbit/s, 11-bit identifiers")
                    let transport = try J2534DiagnosticTransport.bundled()
                    client = DiagnosticOBDClient(transport: transport)
                case .bluetooth(let peripheral):
                    log("Connecting to \(selectedAdapterLabel) over Bluetooth")
                    client = ELM327(channel: try await BLEChannel.open(id: peripheral))
                case .serial(let path):
                    guard !isOpenPort(path) else {
                        throw DiagnosticTransportError.unavailable("This port belongs to an OpenPort 2.0. Select OpenPort 2.0 in the adapter list.")
                    }
                    log("Opening \(path) and finding the adapter's speed")
                    let serial = try await SerialELMChannel.open(path: path)
                    client = ELM327(channel: serial)
                case .network(let host, let port):
                    log("Connecting to the Wi-Fi adapter at \(host):\(port)")
                    client = ELM327(channel: try await TCPELMChannel.open(host: host, port: port))
                }
            }
            let session = OBDSession(client: client)
            connectingSession = session
            guard generation == connectionGeneration, mode == .obd, !Task.isCancelled else {
                session.close()
                return
            }
            attachOBDSession(session, generation: generation)
            let info = try await session.connect()
            guard generation == connectionGeneration, session === obdSession, !Task.isCancelled else {
                session.close()
                return
            }
            obdInfo = info
            vin = info.vin
            vinState = info.vin ?? "Not reported by this car"
            log("Adapter \(info.adapter), protocol \(info.protocolName.isEmpty ? "unknown" : info.protocolName), \(info.supportedPIDs.count) values supported")
            applyOBDParameters()
            connection = .connected
            resetLive()
            startWideband()
            startPolling()
            await readOBDTroubleCodes()
            guard generation == connectionGeneration, session === obdSession, connection.isConnected else { return }
            if extendedValuesOn && client.allowsAutomaticProbing { Task { await discoverExtendedValues() } }
            if let recipeID = UserDefaults.standard.string(forKey: "startRecipe"), let recipe = RecipeCatalog.recipe(id: recipeID), recipeRun == nil {
                section = .recipes
                startRecipe(recipe)
            }
        } catch {
            guard generation == connectionGeneration else {
                connectingSession?.close()
                return
            }
            log("Connect failed: \(error.localizedDescription)")
            connection = .failed(error: error)
            closeOBD()
        }
    }

    func attachOBDSession(_ session: OBDSession, generation: UInt64) {
        session.client.traffic = { [weak self, weak session] direction, text in
            Task { @MainActor in
                guard let self, let session, generation == self.connectionGeneration, session === self.obdSession else { return }
                self.logOBDTraffic(direction, text)
            }
        }
        obdSession = session
        obdNotice = nil
        session.onSkip = { [weak self, weak session] pids in
            Task { @MainActor in
                guard let self, let session, generation == self.connectionGeneration, session === self.obdSession else { return }
                self.obdValuesSkipped(pids)
            }
        }
    }

    /// The car keeps not answering some values: hide them and say so, instead of showing stale numbers.
    func obdValuesSkipped(_ pids: Set<UInt8>) {
        var names: [String] = []
        for pid in pids.sorted() {
            let id = OBDParameters.id(forPID: pid)
            latest[id] = nil
            if pid == 0x0B { latest[OBDParameters.boostID] = nil }
            if let name = OBDParameters.byPID[pid]?.name { names.append(name) }
        }
        obdNotice = "This car does not answer right now: \(names.joined(separator: ", ")). Those values are skipped so the rest stays fast."
    }

    /// Asks the car which extended (Mode 22) values it answers and offers those.
    func discoverExtendedValues() async {
        guard let session = obdSession, connection.isConnected, !extendedSearching else { return }
        guard obdInfo != nil else { return }
        guard session.client.allowsAutomaticProbing else {
            extendedState = "Extended discovery is unavailable for the native engine profile. Subaru-specific readings need verified definitions for the connected ECU."
            return
        }
        let generation = connectionGeneration
        extendedSearching = true
        extendedState = "Looking for extended values…"
        defer { if generation == connectionGeneration { extendedSearching = false } }
        do {
            let found = try await session.discoverExtended()
            guard generation == connectionGeneration, session === obdSession, connection.isConnected else { return }
            extendedDiscovery = found
            extendedIDs = found.ids
            applyOBDParameters()
            var state: String
            if found.ids.isEmpty {
                state = "This car does not answer any of the extended values SubieScope knows. That is normal for most cars, and for Subarus before about 2015."
            } else {
                state = "Found \(found.ids.count) extended value\(found.ids.count == 1 ? "" : "s"). Add them in the Logger."
            }
            // Values the car has and SubieScope cannot name yet. A report from this car is how they get added.
            if found.unnamedCount > 0 {
                state += " Your car also lists \(found.unnamedCount) value\(found.unnamedCount == 1 ? "" : "s") SubieScope has no name for yet. Help > Prepare Report for GitHub… saves a report you can review and attach to an issue."
            }
            extendedState = state
            log(state)
        } catch {
            guard generation == connectionGeneration, session === obdSession else { return }
            extendedState = "Could not look for extended values: \(error.localizedDescription)"
            log(extendedState ?? "")
        }
    }

    private func verifySingleOpenPort() throws {
        refreshPorts()
        guard cables.filter({ $0.chip == .openPort2 }).count <= 1 else {
            throw DiagnosticTransportError.unavailable("Connect exactly one OpenPort 2.0. The native driver does not select a cable by serial path.")
        }
    }

    func closeOBD() {
        diagnosticPollingPaused = false
        let catalogChanged = obdInfo != nil || !ssm4LoggerReads.isEmpty
        ssm4LoggerReads = [:]
        extendedIDs = []
        extendedDiscovery = nil
        extendedState = nil
        extendedSearching = false
        obdNotice = nil
        obdAdapterIsSTN = nil
        checkingAdapterType = false
        obdSession?.stopPolling()
        obdSession?.close()
        obdSession = nil
        mixedCANTransport = nil
        comparisonCANFrames = [:]
        simulatedELM = nil
        obdInfo = nil
        if catalogChanged && mode == .obd { applyOBDParameters() }
    }

    func applyOBDParameters() {
        var list = obdInfo.map { OBDParameters.parameters(supported: $0.supportedPIDs) } ?? OBDParameters.allParameters
        if let profile = activePassiveProfile ?? selectedForesterProfile {
            list.removeAll { broadcastChannel(for: $0.id) != nil }
            list.insert(contentsOf: profile.channels.map(\.parameter), at: 0)
        }
        // Extended values only appear once the car has shown it answers them.
        if extendedValuesOn { list += ExtendedParameters.definitions(for: extendedIDs) }
        list += ssm4LoggerReads.values.sorted { $0.id < $1.id }.map(\.loggerParameter)
        list += widebandParameters
        parameters = list
        parametersByID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        codeDefinitions = []
    }

    // MARK: Polling

    func addSSM4LoggerRead(_ read: SSM4FactoryRead) {
        guard registerSSM4Read(read) else { return }
        loggedIDs.insert(read.id)
    }

    func addSSM4DashboardRead(_ read: SSM4FactoryRead) {
        guard !isRecording, registerSSM4Read(read) else { return }
        if dashboardIDs.contains(read.id) {
            // A saved gauge becomes available again once its ECU is identified in this connection.
            selectionChanged()
        } else {
            setTileStyle(read.id, .needle)
            dashboardIDs.append(read.id)
        }
    }

    private func registerSSM4Read(_ read: SSM4FactoryRead) -> Bool {
        guard connection.isConnected, let native = obdSession?.client as? DiagnosticOBDClient,
              native.transport is J2534DiagnosticTransport,
              native.endpoint.baudRate == read.endpoint.baudRate,
              native.endpoint.extendedID == read.endpoint.extendedID else { return false }
        if ssm4LoggerReads[read.id] == nil {
            ssm4LoggerReads[read.id] = read
            applyOBDParameters()
        }
        return true
    }

    func startOBDPolling(resumeAfterBacklog: Bool = false) {
        guard !diagnosticPollingPaused, !moduleRecordingInProgress, let session = obdSession else { return }
        let items = polledItems.filter { activePassiveProfile == nil || broadcastChannel(for: $0.parameter.id) == nil }
        if isRecording { rotateRecordingIfColumnsChangedForOBD() }
        if activePassiveProfile != nil {
            obdNotice = nil
            let wanted = Set(items.map(\.parameter.id)).union((activePassiveProfile?.channels ?? []).map(\.id))
            for id in latest.keys where !wanted.contains(id) { latest.removeValue(forKey: id) }
        }
        let choice = unitChoice
        let system = unitSystem
        let pressure = pressureUnit
        pollEpoch += 1
        let epoch = pollEpoch
        session.startPolling(items: items, allParameters: parametersByID,
                             factoryReads: Array(ssm4LoggerReads.values), conversionFor: { p in
            if let units = choice[p.id], let c = p.conversions.first(where: { $0.units == units }) { return c }
            return AppModel.preferredConversion(p.conversions, system: system, pressure: pressure)
        }, groupFactoryReads: groupFactoryReads,
           tolerateUnsupportedSelection: activePassiveProfile != nil, resumeAfterBacklog: resumeAfterBacklog,
           onUnavailable: { [weak self] ids in
            Task { @MainActor in
                guard let self, epoch == self.pollEpoch else { return }
                for id in ids { self.latest[id] = nil }
                let names = ids.sorted().compactMap { self.parametersByID[$0]?.name }
                self.obdNotice = "Unavailable on this ECU: " + names.joined(separator: ", ")
            }
        }, onSample: { [weak self] sample in
            Task { @MainActor in
                guard let self, epoch == self.pollEpoch else { return }
                self.ingest(sample)
            }
        }, onError: { [weak self] error, fatal in
            Task { @MainActor in
                guard let self, epoch == self.pollEpoch else { return }
                if case DiagnosticTransportError.preSendBacklog = error {
                    self.pauseDiagnosticPolling(error)
                }
                self.pollFailed(error, fatal: fatal)
            }
        })
    }

    // Both the backlog handler and the module recorder have already stopped the
    // polling plan. Keep dashboard edits from restarting it until manual resume.
    func pauseDiagnosticPolling(_ error: Error) {
        diagnosticPollingPaused = true
        pollError = error.localizedDescription
        for id in latest.keys where broadcastChannel(for: id) == nil && id != AEMWideband.parameterID {
            latest[id] = nil
        }
    }

    func resumeDiagnosticPolling() {
        guard diagnosticPollingPaused, connection.isConnected else { return }
        diagnosticPollingPaused = false
        pollError = nil
        startOBDPolling(resumeAfterBacklog: true)
    }

    private func rotateRecordingIfColumnsChangedForOBD() {
        guard !isRecordingMixedCAN else { return }
        let wanted = recordingColumns.map { $0.id + $0.conversion.units }
        let current = recordedColumnKeys
        if wanted != current {
            stopRecording()
            startRecording()
        }
    }

    // MARK: Trouble codes

    /// A manual request can be the only I/O when no live values are selected.
    /// End a failed native session here as well as in the polling error callback.
    @discardableResult
    func handleNativeFault(_ error: Error, session: OBDSession, generation: UInt64) -> Bool {
        guard generation == connectionGeneration, session === obdSession, connection.isConnected,
              let native = session.client as? DiagnosticOBDClient, !native.transport.isOpen else { return false }
        pollFailed(error, fatal: true)
        return true
    }

    /// OBD-II gives only the code; the description comes from SubieScope's own list of explanations.
    private func codeDefinition(_ code: String) -> DiagnosticCodeDefinition {
        let meaning = TroubleCodeHelp.lookup(code)?.meaning.split(separator: ".").first.map(String.init)
        return DiagnosticCodeDefinition(id: code, name: "\(code) \(meaning ?? "No description for this code in SubieScope's list")",
                                        currentAddress: 0, memorizedAddress: 0, bit: 0)
    }

    func readOBDTroubleCodes() async {
        guard let session = obdSession, connection.isConnected else { return }
        let generation = connectionGeneration
        codeReadState = .reading
        freezeFrame = nil
        freezeFrameError = nil
        var reportCompletedAt = Date()
        #if os(macOS)
        let snapshotContext = diagnosticWorkspace.context(model: self, source: ssm4Source)
        let snapshotBlock = (session.client as? DiagnosticOBDClient).map {
            DiagnosticSnapshot.Block(endpoint: $0.endpoint, name: $0.endpoint == .engine ? "Engine" : nil)
        } ?? .engine
        var snapshotGroups: [(status: String, codes: [DiagnosticCodeDefinition])] = []
        func capture(frame: FreezeFrame? = nil, note: String) {
            diagnosticWorkspace.recordEngineCodes(context: snapshotContext, id: "engine-obd", title: "Engine · Generic OBD",
                                                  capturedAt: reportCompletedAt, groups: snapshotGroups,
                                                  frame: frame, lines: frame == nil ? [] : freezeFrameLines, note: note, block: snapshotBlock)
        }
        #endif
        do {
            let report = try await session.run { client in try client.readTroubleCodes() }
            guard generation == connectionGeneration, session === obdSession, connection.isConnected else { return }
            let confirmed = report.confirmed + report.permanent.filter { !report.confirmed.contains($0) }
            currentCodes = confirmed.map(codeDefinition)
            memorizedCodes = report.pending.filter { !confirmed.contains($0) }.map(codeDefinition)
            reportCompletedAt = Date()
            #if os(macOS)
            snapshotGroups = [("Confirmed", report.confirmed.map(codeDefinition)),
                              ("Pending", report.pending.map(codeDefinition)),
                              ("Permanent", report.permanent.map(codeDefinition))]
            capture(note: "Freeze frame was not captured with this report.")
            #endif
            log("Trouble codes: \(currentCodes.count) confirmed, \(memorizedCodes.count) pending")
            if handleNativeFault(DiagnosticTransportError.disconnected, session: session, generation: generation) {
                codeReadState = .read(reportCompletedAt)
                return
            }
        } catch {
            guard generation == connectionGeneration, session === obdSession else { return }
            codeReadState = .failed(error.localizedDescription)
            log("Reading trouble codes failed: \(error.localizedDescription)")
            handleNativeFault(error, session: session, generation: generation)
            return
        }

        // Freeze frame is optional. Its failure must neither erase a completed DTC
        // report nor leave a failed native helper looking connected.
        do {
            let frame = try await session.run { client in try FreezeFrame.read(from: client) }
            guard generation == connectionGeneration, session === obdSession, connection.isConnected else { return }
            codeReadState = .read(reportCompletedAt)
            if handleNativeFault(DiagnosticTransportError.disconnected, session: session, generation: generation) {
                freezeFrameError = "Freeze frame was not read because the native connection ended. The trouble-code report was completed."
                return
            }
            freezeFrame = frame
            #if os(macOS)
            capture(frame: frame, note: frame?.summary ?? "The ECU reported no freeze frame.")
            #endif
            log(frame.map { "Freeze frame: stored for \($0.code), \($0.readings.count) values" } ?? "Freeze frame: none reported")
        } catch {
            guard generation == connectionGeneration, session === obdSession else { return }
            codeReadState = .read(reportCompletedAt)
            freezeFrameError = "Freeze frame was not read: \(error.localizedDescription). The trouble-code report was completed."
            #if os(macOS)
            capture(note: "Freeze frame could not be read: \(error.localizedDescription)")
            #endif
            log(freezeFrameError ?? "")
            handleNativeFault(error, session: session, generation: generation)
        }
    }

    func clearOBDTroubleCodes() async {
        guard let session = obdSession, connection.isConnected else { return }
        let generation = connectionGeneration
        clearState = "Clearing…"
        do {
            try await session.run { client in try client.clearTroubleCodes() }
            guard generation == connectionGeneration, session === obdSession, connection.isConnected else { return }
            clearState = "The clear request completed. Read trouble codes again to check the ECU's status; active faults may return."
            log("Trouble codes cleared")
            currentCodes = []
            memorizedCodes = []
            freezeFrame = nil
            freezeFrameError = nil
            codeReadState = .idle
        } catch {
            guard generation == connectionGeneration, session === obdSession else { return }
            clearState = "Clearing failed: \(error.localizedDescription)"
            log(clearState ?? "")
            handleNativeFault(error, session: session, generation: generation)
        }
    }

    // MARK: Console

    func logOBDTraffic(_ direction: ELMTrafficDirection, _ text: String) {
        if trafficLogBudget > 0 {
            trafficLogBudget -= 1
            DiagnosticLog.shared.debug("obd", "\(direction == .sent ? "->" : "<-") \(text)")
        }
        guard consoleCapturesTraffic else { return }
        appendConsole(ConsoleLine(id: nextConsoleID(), time: Date(), kind: direction == .sent ? .sent : .received, text: text))
    }
}
