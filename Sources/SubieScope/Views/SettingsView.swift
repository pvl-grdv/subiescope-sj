import AppKit
import SSMKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(SSM4ReferenceSource.self) private var ssm4Source
    @Environment(DiagnosticWorkspace.self) private var workspace
    @Environment(\.openWindow) private var openWindow
    @State private var choosingSSM4 = false

    var body: some View {
        @Bindable var model = model
        @Bindable var workspace = workspace
        TabView(selection: $workspace.settingsTab) {
            Form {
                LabeledContent("Other connections") {
                    Button("Choose Connection Type…") { model.showModeChooser = true }
                        .disabled(model.connection.isConnected || model.connection == .connecting)
                }
                Picker("Units", selection: $model.unitSystem) {
                    Text("Metric (°C, kPa, km/h)").tag(UnitSystem.metric)
                    Text("Imperial (°F, psi, mph)").tag(UnitSystem.imperial)
                }
                Picker("Pressure", selection: $model.pressureUnit) {
                    ForEach(PressureUnit.allCases) { Text($0.title).tag($0) }
                }
                Text("Boost and other pressures in kPa, bar or psi. You can still pick other units per parameter in the Logger.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                LabeledContent("Logs folder") {
                    HStack {
                        Text(model.logsFolder.path)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("Change…") { chooseLogsFolder() }
                    }
                }

                Toggle("Check for updates automatically", isOn: $model.autoUpdateCheck)
                Text("Once a day when SubieScope opens, it asks GitHub for the newest version and tells you when there is one. Nothing about you or your car is sent. You can always look yourself with SubieScope > Check for Updates.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if model.mode == .obd {
                    Toggle("Extended values (experimental)", isOn: $model.extendedValuesOn)
                    Text("Asks the car for manufacturer specific values such as AVCS (VVT) angles, knock and boost control, using OBD-II Mode 22. It is meant for Subarus from about 2015, including cars with the FA20 or FA24 engine. It might work on yours, but it has not been tested on a real car yet. The values come from community data, so check them against what you expect. Nothing is shown when your car does not answer.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Toggle("Advanced mode (ROM reading and editing)", isOn: Binding(
                    get: { model.advancedMode },
                    set: { wantsOn in
                        if wantsOn { model.showAdvancedDisclaimer = true }   // ask first; enable only on accept
                        else { model.advancedMode = false }
                    }))
                Text("Unlocks the ROM Editor: opening and editing a ROM file (an ECU tune) on your Mac, and reading the ROM from the car with an OBDLink adapter or a Tactrix OpenPort. It never writes to the car. It is risky and for advanced users, so you have to accept a warning before it turns on.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Let the command line tool control the app (developer)", isOn: $model.remoteControlOn)
                Text("Lets programs you run on this Mac send read-only requests to the connected adapter through subiescope-cli. Off by default. Nothing that clears codes or writes to the car gets through.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if model.mode == .ssm {
                    Picker("Tactrix OpenPort 2.0 talks over", selection: $model.openPortCAN) {
                        Text("K-line").tag(false)
                        Text("CAN (experimental)").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.connection == .connecting)
                    Text(AppModel.openPortCANNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle("Fast poll (continuous mode)", isOn: $model.fastPoll)
                    Text("The ECU keeps sending values without being asked each time, roughly doubling the sample rate. Turn it off if logging stalls.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("General", systemImage: "gearshape") }
            .tag(DiagnosticSettingsTab.general)

            Form {
                Toggle("Log an AEM wideband gauge (experimental)", isOn: $model.widebandOn)
                Text("Reads a separate AEM wideband air/fuel gauge through its serial output and adds it to the Dashboard, the Logger and your recorded logs, next to the values from the car. For the X-Series (30-0300) and the UEGO gauges (30-4100, 30-4110), set to AFR or lambda. Not tested with a real gauge yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if model.widebandOn {
                    Picker("Gauge port", selection: $model.widebandPortID) {
                        Text("Choose a port").tag(String?.none)
                        // A saved port that is not plugged in right now still needs its row.
                        if let saved = model.widebandPortID, !model.widebandPorts.contains(where: { $0.path == saved }) {
                            Text("\((saved as NSString).lastPathComponent) (not plugged in)").tag(Optional(saved))
                        }
                        ForEach(model.widebandPorts) { port in
                            Text(port.displayName).tag(Optional(port.path))
                        }
                    }
                    .disabled(model.isDemo && model.connection.isConnected)
                    Text("The gauge needs a USB to RS-232 serial adapter of its own: the cable or adapter that goes to the car can't be shared. Connect the gauge's blue wire to pin 2 (receive) of the adapter's 9-pin plug, and pin 5 (ground) to the gauge's ground.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    LabeledContent("Status") {
                        Text(model.widebandStatusText)
                            .foregroundStyle(model.widebandHasProblem ? .orange : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("The gauge is in the Logger as \"AEM Wideband A/F\", already ticked. Add it to the Dashboard from there with the gauge button.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Wideband", systemImage: "gauge.with.needle") }
            .tag(DiagnosticSettingsTab.wideband)
            .onAppear { model.refreshPorts() }

            Form {
                Section("RomRaider") {
                    if let defs = model.definitions {
                        LabeledContent("Loaded", value: defs.sourceURL.lastPathComponent)
                        LabeledContent("Version", value: defs.version ?? "?")
                        LabeledContent("Contents", value: "\(defs.standard.count) standard, \(defs.extended.count) ECU specific, \(defs.switches.count) switches, \(defs.codes.count) trouble codes")
                    }
                    if let error = model.definitionsError {
                        Text(error).foregroundStyle(.red)
                    }
                    HStack {
                        Button("Choose Definition File…") { chooseDefinitions() }
                        Button("Use Downloaded") { model.useBundledDefinitions() }
                        Button(model.downloadingDefinitions ? "Downloading…" : "Download Again") {
                            Task { await model.downloadDefinitions() }
                        }
                        .disabled(model.downloadingDefinitions)
                    }
                    Text("SubieScope reads RomRaider logger definitions (logger_METRIC_EN_v370.xml or newer). Newer files add ECU IDs and parameters.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Link("RomRaider logger definitions", destination: URL(string: "https://www.romraider.com/forum/post66788.html")!)
                }

                Section("Subaru SSM4") {
                    if let selection = ssm4Source.selection {
                        LabeledContent("Source", value: selection.url.lastPathComponent)
                    }
                    HStack {
                        Button("Choose SSM4 Data…") { choosingSSM4 = true }
                        if ssm4Source.canRemoveSource {
                            Button("Remove Source") { ssm4Source.clear() }
                        }
                        if ssm4Source.selection != nil {
                            Button("Show Blocks") {
                                workspace.closeSnapshot()
                                model.section = .ecuInfo
                                openWindow(id: "main")
                            }
                        }
                    }
                    .disabled(ssm4Source.isLoading)
                    Picker("Factory Label Language", selection: Binding(
                        get: { ssm4Source.language },
                        set: { language in Task { await ssm4Source.selectLanguage(language) } }
                    )) {
                        ForEach(SSM4Installation.LabelLanguage.allCases, id: \.self) {
                            Text($0.title).tag($0)
                        }
                    }
                    .disabled(ssm4Source.isLoading || (ssm4Source.selection != nil && ssm4Source.selection?.installation == nil))
                    Toggle("Group engine charging readings (experimental)", isOn: $model.groupFactoryReads)
                    Text("With OpenPort, selected factory battery voltage, battery current and alternator duty can share one request. SubieScope returns to individual reads if the engine ECU declines the group.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if ssm4Source.isLoading { ProgressView("Reading SSM4 data…") }
                    if let message = ssm4Source.message { Text(message).foregroundStyle(.secondary) }
                    Text("Standard OBD-II readings and the built-in Forester CAN gauges work without SSM4 files. Load a decoded SSM4 folder or its VehicleSystem.xml for factory definitions and live factory reads through OpenPort. An exported JSON catalog provides the offline reference.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Diagnostic Data", systemImage: "doc.text") }
            .tag(DiagnosticSettingsTab.definitions)
            .task { await ssm4Source.restore() }
            .fileImporter(isPresented: $choosingSSM4, allowedContentTypes: SSM4ReferenceSource.contentTypes) { result in
                Task { await ssm4Source.open(result) }
            }

            AboutView()
                .tabItem { Label("About", systemImage: "info.circle") }
                .tag(DiagnosticSettingsTab.about)
        }
        .frame(width: 560, height: 360)
    }

    private func chooseLogsFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = model.logsFolder
        if panel.runModal() == .OK, let url = panel.url { model.logsFolder = url }
    }

    private func chooseDefinitions() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.xml]
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url { model.loadDefinitions(from: url) }
    }
}
