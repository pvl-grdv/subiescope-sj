import SSMKit
import SwiftUI

@main
struct SubieScopeApp: App {
    @Environment(\.locale) private var locale
    @Environment(\.openWindow) private var openWindow
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel.shared

    var body: some Scene {
        // One main window: every view shares the same connection and model.
        Window("SubieScope", id: "main") {
            ContentView()
                .environment(model)
                .environment(model.ssm4Source)
                .environment(model.diagnosticWorkspace)
                .frame(minWidth: 1020, minHeight: 640)
        }
        .defaultSize(width: 1280, height: 820)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About SubieScope") { About.showPanel() }
                Button("Check for Updates…") { Task { await model.checkForUpdates(manual: true) } }
                    .disabled(model.checkingForUpdates)
            }
            CommandGroup(replacing: .help) {
                if let repository = Links.repository, let issues = Links.issues {
                    Button("SubieScope on GitHub") { NSWorkspace.shared.open(repository) }
                    Button("Report a Problem…") { NSWorkspace.shared.open(issues) }
                }
                Button("Prepare Report for GitHub…") { DiagnosticReporter.send(model: model) }
                Button("Save Diagnostic Report…") { DiagnosticReporter.save(model: model) }
                Button("Show Log in Finder") { DiagnosticReporter.revealLog() }
                Divider()
                Button("Buy Me a Coffee ☕︎") { NSWorkspace.shared.open(About.coffeeURL) }
            }
            CommandGroup(replacing: .newItem) {
                Button("Open Recording…") { openLogPanel(model) }
                    .keyboardShortcut("o", modifiers: [.command])
                Button("Open Recording in New Window…") {
                    if let url = chooseRecording(in: model.logsFolder) {
                        openWindow(id: "recording", value: url)
                    }
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            }
            CommandMenu("Car") {
                ConnectionActionButton()
                    .environment(model)
                    .keyboardShortcut("k", modifiers: [.command])
                Button(model.isRecording ? "Stop Recording" : "Start Recording") { model.toggleRecording() }
                    .keyboardShortcut("r", modifiers: [.command])
                    .disabled(!model.isRecording && !model.canStartRecording)
                Divider()
                Button("Read Trouble Codes") {
                    model.diagnosticWorkspace.showCodeCatalog = false
                    model.section = .diagnostics
                    Task { await model.readTroubleCodes() }
                }
                .disabled(!model.connection.isConnected || model.diagnosticWorkspace.isShowingSaved)
                Divider()
                Button("Setup Wizard…") { model.showWizard = true }
                    .disabled(model.connection == .connecting)
                Button("Connection Type…") { model.showModeChooser = true }
                    .disabled(model.connection.isConnected || model.connection == .connecting)
                if model.mode == .obd {
                    Button("Refresh Adapter List") { model.restartBLEScan() }
                } else {
                    Button("Refresh Cable List") { model.refreshPorts() }
                    Button("Cable Setup…") { model.showCableSetup = true }
                }
            }
            CommandGroup(after: .sidebar) {
                ForEach(Array(AppSection.allCases.enumerated()), id: \.element) { index, section in
                    Button(section.desktopTitle(in: locale)) { model.section = section }
                        .keyboardShortcut(KeyEquivalent(Character("\((index + 1) % 10)")), modifiers: [.command])
                }
            }
        }

        WindowGroup("Recording", id: "recording", for: URL.self) { $url in
            RecordingWindowView(url: url, workspace: model)
                .frame(minWidth: 700, minHeight: 500)
        }
        .defaultSize(width: 900, height: 680)
        .defaultLaunchBehavior(.suppressed)
        .windowToolbarStyle(.unified)
        .commandsRemoved()

        Settings {
            SettingsView()
                .environment(model)
                .environment(model.ssm4Source)
                .environment(model.diagnosticWorkspace)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    #if DEBUG
    func applicationWillFinishLaunching(_ notification: Notification) {
        // A run that only serves the page must not put a window on the screen, not even for a moment.
        if WebDevServer.isAskedFor { NSApp.setActivationPolicy(.prohibited) }
    }
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A bare executable (swift run) is not a real app bundle: make it behave like one.
        #if DEBUG
        // -webDev: this run only serves the Windows app's page (see WebDevServer), without a window.
        if WebDevServer.isAskedFor {
            WebDevServer.startIfAskedFor()
            return
        }
        #endif
        if Bundle.main.bundleURL.pathExtension != "app" {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        #if DEBUG
        if WebDevServer.isAskedFor { return false }
        #endif
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        DiagnosticLog.shared.markCleanExit()
    }

    /// Recordings opened from Finder or dropped on the Dock icon.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: { RecordingFormat(url: $0) != nil }) else { return }
        Task { @MainActor in openRecording(url, in: AppModel.shared) }
    }
}
