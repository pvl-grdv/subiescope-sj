import Foundation
import SSMKit

/// The app side of the command line remote control: turns the text commands of `subiescope-cli remote`
/// into actions on the connected OBD-II adapter. Every command is written to the diagnostic log.
extension AppModel {
    static let remoteHelp = [
        "Commands (subiescope-cli remote <command>):",
        "  status                 connection state, adapter, protocol, speed",
        "  adapters               native OpenPort, Bluetooth adapters, USB ports and the Wi-Fi address",
        "  select <name>          choose an adapter by (part of) its name, or 'demo'",
        "                         'openport [standardOBD|foresterSJ]' or 'wifi <address:port>' or an ELM /dev/ path",
        "  connect / disconnect   connect the selected adapter, or let go",
        "  send <request>         ELM adapters only: send a read request, e.g. send 010C or send 22 10B4",
        "                         AT commands too (ATSH7A2). Native OpenPort does not emulate ELM commands.",
        "  release                ELM adapters only: restore headers/filters and resume live polling",
        "  resume                 resume diagnostic polling paused by a J2534 receive backlog",
        "  values                 the latest live values",
        "  pick <name>            add a value to the dashboard and the log by (part of) its name",
        "  codes                  read trouble codes",
    ]

    /// Starts or stops the control socket to match the setting.
    func applyRemoteControl() {
        remoteServer?.stop()
        remoteServer = nil
        guard UserDefaults.standard.bool(forKey: "remoteControl") else { return }
        let server = RemoteServer { [weak self] line in
            guard let self else { return ["The app is closing."] }
            return Self.onMain { await self.handleRemote(line) }
        }
        do {
            try server.start()
            remoteServer = server
            log("Command line control is on")
        } catch {
            log("Command line control could not start: \(error.localizedDescription)")
        }
    }

    /// Runs async work on the main actor from the socket's background thread and waits for the answer.
    private nonisolated static func onMain(_ work: @escaping @MainActor @Sendable () async -> [String]) -> [String] {
        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: [String] = []
        Task { @MainActor in
            result = await work()
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + 90) == .timedOut { return ["Timed out waiting for the app."] }
        return result
    }

    func handleRemote(_ line: String) async -> [String] {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let command = trimmed.split(separator: " ", maxSplits: 1).first.map { String($0).lowercased() } ?? ""
        let argument = trimmed.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        DiagnosticLog.shared.info("remote", "> \(trimmed)")
        switch command {
        case "", "help": return Self.remoteHelp
        case "status": return remoteStatus()
        case "adapters":
            // A scan may not be running (for instance after a crash, when the app starts without scanning): start one.
            if bleStatus == .idle {
                startBLEScan()
                try? await Task.sleep(for: .seconds(6))
            }
            refreshPorts()
            func mark(_ id: String) -> String { id == selectedAdapterID ? "  (selected)" : "" }
            var lines = bleAdapters.map { "\($0.name)\(mark($0.id))  rssi \($0.rssi)" }
            if lines.isEmpty { lines = ["No Bluetooth adapters in range. \(bleStatus.message ?? "Is it plugged in with the ignition ON?")"] }
            if Self.nativeOpenPortAvailable { lines.append("\(Self.nativeOpenPortLabel)\(mark(Self.nativeOpenPortID)); connect exactly one OpenPort") }
            lines += elmSerialPorts.map { "\(Self.usbAdapterLabel($0))\(mark(Self.usbAdapterID($0)))" }
            lines.append("\(wifiAdapterLabel)\(mark(wifiAdapterID))")
            return lines
        case "select":
            guard !connection.isConnected && connection != .connecting else { return ["Disconnect or cancel the current connection before changing adapters."] }
            let wanted = argument.lowercased()
            guard !wanted.isEmpty else { return ["Choose an adapter: select openport, select demo, or adapters to list choices."] }
            let words = wanted.split(whereSeparator: \.isWhitespace)
            if words.first == "openport" || wanted == Self.nativeOpenPortID {
                guard Self.nativeOpenPortAvailable else { return ["OpenPort 2.0 is available on macOS only."] }
                if words.count > 1 {
                    guard words.count == 2, let profile = PassiveCANProfile(selection: String(words[1])) else {
                        return ["Choose a vehicle profile: " + PassiveCANProfile.allCases.map(\.rawValue).joined(separator: ", ")]
                    }
                    passiveCANProfile = profile
                }
                selectedAdapterID = Self.nativeOpenPortID
                return ["Selected \(Self.nativeOpenPortLabel) · \(passiveCANProfile.title). Connect exactly one OpenPort."]
            }
            if wanted == "demo" { selectedAdapterID = Self.demoOBDID; return ["Selected the demo adapter."] }
            if wanted == "wifi" || wanted.hasPrefix("wifi ") {
                let address = argument.dropFirst(4).trimmingCharacters(in: .whitespaces)
                if !address.isEmpty { wifiAddress = address }
                selectedAdapterID = wifiAdapterID
                return ["Selected the \(wifiAdapterLabel)."]
            }
            if wanted.hasPrefix("/dev/") {
                guard !isOpenPort(argument) else { return ["Use select openport for this cable; it is not an ELM327 serial adapter."] }
                selectedAdapterID = OBDAdapterLink.serial(path: argument).id
                return ["Selected the serial port \(argument)."]
            }
            if let match = bleAdapters.first(where: { $0.name.lowercased().contains(wanted) }) {
                selectedAdapterID = match.id
                return ["Selected \(match.name)."]
            }
            refreshPorts()
            if let port = elmSerialPorts.first(where: { $0.displayName.lowercased().contains(wanted) }) {
                selectedAdapterID = Self.usbAdapterID(port)
                return ["Selected \(Self.usbAdapterLabel(port))."]
            }
            return ["No adapter matching \"\(argument)\". Try: adapters"]
        case "connect":
            if mode != .obd { setMode(.obd) }
            await connect()
            return remoteStatus()
        case "disconnect":
            disconnect()
            return ["Disconnected."]
        case "send": return await remoteSend(argument)
        case "release": return await remoteRelease()
        case "resume":
            guard diagnosticPollingPaused, connection.isConnected else { return ["Diagnostic polling is not paused."] }
            resumeDiagnosticPolling()
            return ["Requested diagnostic polling to resume."]
        case "values":
            if latest.isEmpty { return ["No live values yet."] }
            return parameters.compactMap { p in
                latest[p.id].map { "\(p.displayName): \($0)" + (conversion(for: p).map { " \($0.displayUnits)" } ?? "") }
            }
        case "pick":
            guard !argument.isEmpty else { return ["Choose a parameter name or ID: pick <parameter>"] }
            let name = argument.lowercased()
            let obd = OBDParameters.catalog.first { $0.id.lowercased() == name || $0.name.lowercased() == name }
            let mapped = obd.flatMap { broadcastChannel(for: $0.id) }.flatMap { parametersByID[$0.id] }
            guard let match = mapped ?? parameters.first(where: { $0.id.lowercased() == name })
                ?? parameters.first(where: { $0.displayName.lowercased() == name })
                ?? parameters.first(where: { $0.displayName.lowercased().contains(name) }) else {
                return ["No value matching \"\(argument)\". Available: " + parameters.prefix(60).map(\.displayName).joined(separator: ", ")]
            }
            if !dashboardIDs.contains(match.id) { dashboardIDs.append(match.id) }
            loggedIDs.insert(match.id)
            return ["Added \(match.displayName) (\(match.id))."]
        case "codes":
            guard connection.isConnected else { return ["Not connected. Use: connect"] }
            let generation = connectionGeneration
            await readTroubleCodes()
            if case .failed(let message) = connection { return ["Connection failed: \(message)"] }
            guard generation == connectionGeneration, connection.isConnected else { return ["The connection changed before trouble codes were read."] }
            if case .failed(let message) = codeReadState { return ["Could not read trouble codes: \(message)"] }
            return ["Confirmed: \(currentCodes.map(\.code).joined(separator: " ").nonEmpty ?? "none")",
                    "Pending: \(memorizedCodes.map(\.code).joined(separator: " ").nonEmpty ?? "none")"]
        default: return ["Unknown command \"\(command)\".", ""] + Self.remoteHelp
        }
    }

    private func remoteStatus() -> [String] {
        var lines = ["Mode: \(mode.title)", "Connection: \(connection)", "Adapter: \(selectedAdapterLabel)"]
        if diagnosticPollingPaused {
            lines.append("Diagnostic polling paused. \(DiagnosticTransportError.preSendBacklog.localizedDescription)")
        }
        if let profile = activePassiveProfile ?? selectedForesterProfile {
            lines.append("Vehicle profile: \(profile.title)")
        }
        if activePassiveProfile != nil {
            lines.append("Protocol: CAN 500 kbit/s · 11-bit identifiers")
            let items = polledItems
            let broadcasts = items.filter { broadcastChannel(for: $0.parameter.id) != nil }.count
            let diagnostics = items.filter { broadcastChannel(for: $0.parameter.id) == nil && $0.parameter.id != AEMWideband.parameterID }.count
            lines.append("Selected: \(broadcasts) broadcast, \(diagnostics) diagnostic")
        } else if let info = obdInfo {
            lines.append("Adapter version: \(info.adapter)")
            lines.append("Protocol: \(info.protocolName.isEmpty ? "unknown" : info.protocolName)")
            lines.append("Supported values: \(info.supportedPIDs.count)")
        }
        if connection.isConnected && activePassiveProfile == nil { lines.append(String(format: "Speed: %.1f samples/s", samplesPerSecond)) }
        if remoteHold { lines.append("Live polling is paused for your raw requests. Use: release") }
        return lines
    }

    private func remoteSend(_ request: String) async -> [String] {
        if let reason = CommandPolicy.check(request) {
            DiagnosticLog.shared.warning("remote", "Refused: \(request) (\(reason))")
            return ["Refused: \(reason)"]
        }
        guard connection.isConnected, let session = obdSession else { return ["Not connected. Use: connect"] }
        guard session.client is ELM327 else {
            return ["Native OpenPort accepts typed diagnostic operations, not ELM text or AT commands. Use codes or values; raw send is unavailable for this profile."]
        }
        let generation = connectionGeneration
        // Raw requests change the adapter's state (headers, filters), so live polling waits until 'release'.
        if !remoteHold {
            remoteHold = true
            session.stopPolling()
        }
        let text = request.filter { !$0.isWhitespace }
        do {
            let lines = try await session.run { client in
                guard let elm = client as? ELM327 else { throw DiagnosticTransportError.unavailable("Raw ELM commands are unavailable for this adapter.") }
                return try elm.send(text, timeout: 3)
            }
            guard generation == connectionGeneration, session === obdSession else { return ["The connection changed before the reply arrived."] }
            return lines.isEmpty ? ["(no reply)"] : lines
        } catch {
            guard generation == connectionGeneration, session === obdSession else { return ["The connection changed before the request completed."] }
            handleNativeFault(error, session: session, generation: generation)
            return ["Error: \(error.localizedDescription)"]
        }
    }

    private func remoteRelease() async -> [String] {
        guard remoteHold, let session = obdSession else { return ["Nothing to release."] }
        guard session.client is ELM327 else { return ["ELM header and filter resets are unavailable for the native OpenPort profile."] }
        let generation = connectionGeneration
        do {
            try await session.run { client in
                guard let elm = client as? ELM327 else { throw DiagnosticTransportError.unavailable("This adapter does not accept ELM commands.") }
                _ = try elm.send("ATSH7DF")
                _ = try elm.send("ATAR")
                _ = try elm.send("ATCAF1")
            }
            guard generation == connectionGeneration, session === obdSession, connection.isConnected else { return ["The connection changed; polling was not resumed."] }
            remoteHold = false
            startPolling()
            return ["Released: header and filters reset, live polling resumed."]
        } catch {
            guard generation == connectionGeneration, session === obdSession else { return ["The connection changed; polling was not resumed."] }
            handleNativeFault(error, session: session, generation: generation)
            return ["Could not restore the ELM adapter: \(error.localizedDescription). Polling remains paused; disconnect when ready."]
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
