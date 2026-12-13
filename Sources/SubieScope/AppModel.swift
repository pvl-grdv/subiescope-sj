import Foundation
import Observation
import SSMKit

struct ChartPoint: Identifiable, Hashable {
    let id: Int
    let t: Double
    let value: Double
}

struct ConsoleLine: Identifiable {
    let id: Int
    let time: Date
    let kind: SSMTrafficDirection?
    let text: String
}

enum AppSection: String, CaseIterable, Identifiable {
    case dashboard, logger, recipes, diagnostics, ecuInfo, logs, dyno, rom, console
    #if os(macOS)
    case monitor
    #endif
    var id: String { rawValue }

    var title: String {
        switch self {
        case .dashboard: return "Dashboard"
        case .logger: return "Logger"
        #if os(macOS)
        case .monitor: return "Data Monitor"
        #endif
        case .recipes: return "Troubleshooting"
        case .diagnostics: return "Trouble Codes"
        case .ecuInfo: return "ECU Info"
        case .logs: return "Recorded Logs"
        case .dyno: return "Virtual Dyno"
        case .rom: return "ROM Editor"
        case .console: return "Console"
        }
    }

    var symbol: String {
        switch self {
        case .dashboard: return "gauge.with.dots.needle.67percent"
        case .logger: return "waveform.path.ecg"
        #if os(macOS)
        case .monitor: return "chart.xyaxis.line"
        #endif
        case .recipes: return "stethoscope"
        case .diagnostics: return "exclamationmark.triangle"
        case .ecuInfo: return "cpu"
        case .logs: return "doc.text.magnifyingglass"
        case .dyno: return "chart.line.uptrend.xyaxis"
        case .rom: return "memorychip"
        case .console: return "terminal"
        }
    }
}

enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case connected
    case failed(ConnectionFailure)

    static func failed(_ message: String) -> Self {
        .failed(.init(message: message))
    }

    static func failed(error: Error, message: String? = nil) -> Self {
        .failed(.init(message: message ?? error.localizedDescription, error: error))
    }

    var isConnected: Bool { self == .connected }
}

struct ConnectionFailure: Equatable {
    let message: String
    private let openPortDisconnected: Bool

    init(message: String, error: Error? = nil) {
        self.message = message
        if case .driver(_, 8, _)? = error as? DiagnosticTransportError { // J2534 ERR_DEVICE_NOT_CONNECTED
            openPortDisconnected = true
        } else {
            openPortDisconnected = false
        }
    }

    var title: String { openPortDisconnected ? "OpenPort disconnected" : "Can't reach the car" }

    var detail: String {
        if openPortDisconnected {
            return "Check the USB cable and port, then press Connect when ready."
        }
        return message.components(separatedBy: ". ").first.map { $0.hasSuffix(".") ? $0 : $0 + "." } ?? message
    }
}

enum UnitSystem: String, CaseIterable, Identifiable {
    case metric, imperial
    var id: String { rawValue }
}

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    static let demoPortID = "demo"
    static let historySeconds: Double = 60

    // MARK: Navigation
    var section: AppSection = .dashboard {
        didSet {
            #if os(macOS)
            diagnosticWorkspace.navigation.section = section.rawValue
            #endif
        }
    }
    #if os(macOS)
    let ssm4Source = SSM4ReferenceSource()
    let monitor = MonitorWorkspace()
    let diagnosticWorkspace = DiagnosticWorkspace()
    #endif

    // MARK: Ports and connection
    var ports: [SerialPortInfo] = []
    var selectedPortID: String? {
        // The demo car is a one-off choice: it must not stay selected the next time the app starts.
        didSet { if selectedPortID != Self.demoPortID { UserDefaults.standard.set(selectedPortID, forKey: "selectedPort") } }
    }
    var connection: ConnectionState = .disconnected
    /// Invalidates all asynchronous work from an earlier connection attempt.
    @ObservationIgnored var connectionGeneration: UInt64 = 0
    var identity: ECUIdentity?
    var isDemo = false
    private var session: SSMSession?
    private var demoECU: DemoECU?
    /// A simulated Tactrix OpenPort between the app and the demo car (testing: -demoCable openport).
    private var demoOpenPort: SimulatedOpenPort?
    /// Whether a Tactrix OpenPort 2.0 is used as the cable in SSM mode. On a Mac it always is, like
    /// any other cable: it has run on a real cable and car there. On a PC it never has, so there it
    /// stays a setting, experimental and off until someone turns it on.
    var openPortOn: Bool = AppModel.openPortIsBuiltIn || UserDefaults.standard.bool(forKey: "openPortOn") {
        didSet {
            if Self.openPortIsBuiltIn {
                if !openPortOn { openPortOn = true }
                return
            }
            UserDefaults.standard.set(openPortOn, forKey: "openPortOn")
            refreshPorts()
        }
    }
    /// True where the OpenPort needs no setting to be used.
    static var openPortIsBuiltIn: Bool {
        #if os(Windows)
        return false
        #else
        return true
        #endif
    }
    /// Which line a Tactrix OpenPort talks to the ECU over: the K-line, or (experimental) CAN.
    var openPortCAN: Bool = UserDefaults.standard.bool(forKey: "openPortCAN") {
        didSet {
            UserDefaults.standard.set(openPortCAN, forKey: "openPortCAN")
            // Connected through an OpenPort, the choice takes effect at once: the app connects again
            // over the other line.
            if oldValue != openPortCAN, openPortSession != nil, connection.isConnected {
                Task { await connect() }
            }
        }
    }
    /// How the app talks to the ECU in SSM mode, for the ECU Info page.
    var ssmProtocolText: String {
        session?.overCAN == true ? "SSM over CAN (ISO 15765), 500 kbit/s" : "SSM2 over K-line (ISO 9141), 4800 baud 8N1"
    }
    /// Fast poll is the K-line's: over CAN every request is answered at once anyway.
    var fastPollText: String {
        session?.overCAN == true ? "Not needed over CAN" : (fastPoll ? "On" : "Off")
    }
    /// The sentence under that setting, on both fronts.
    static let openPortCANNote = "Select the transport for legacy Subaru SSM. Available readings depend on the ECU and its definitions; some ECU-specific values may be unavailable over CAN. Changing this while connected reconnects over the selected line. For native OpenPort engine OBD-II, choose OBD-II and OpenPort 2.0."
    /// Whether the cable in use, or the one chosen to connect with, is a Tactrix OpenPort: that is
    /// when the choice between the K-line and CAN means something.
    var openPortIsTheCable: Bool {
        guard mode == .ssm, openPortOn else { return false }
        if connection.isConnected || connection == .connecting { return session?.openPort != nil }
        return isOpenPort(selectedPortID)
    }
    /// The SSM session while connected through a Tactrix OpenPort, for reading a ROM over its CAN side.
    var openPortSession: SSMSession? { session?.openPort == nil ? nil : session }

    // MARK: Connection mode (SSM cable or OBD-II adapter)
    var mode: ConnectionMode = .saved {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "connectionMode") }
    }
    /// The "which one do I need" sheet: Car > Connection Type.
    var showModeChooser = false
    /// The first-run wizard (also Car > Setup Wizard).
    var showWizard = false
    /// The last run ended without a clean exit: offer to send a report.
    var showCrashPrompt = false
    /// Traffic lines still to be written to the log file for this connection (the start says the most).
    @ObservationIgnored var trafficLogBudget = 250
    var bleAdapters: [BLEAdapter] = []
    var bleStatus: BLEStatus = .idle
    var selectedAdapterID: String? {
        didSet {
            if selectedAdapterID != Self.demoOBDID { UserDefaults.standard.set(selectedAdapterID, forKey: "selectedAdapter") }
            if oldValue != selectedAdapterID && (oldValue == Self.nativeOpenPortID || selectedAdapterID == Self.nativeOpenPortID) {
                reloadAdapterSelection()
            }
        }
    }
    /// Address of a Wi-Fi adapter, as typed: "192.168.0.10:35000" is what nearly all of them use.
    var wifiAddress: String = UserDefaults.standard.string(forKey: "wifiAdapterAddress") ?? OBDAdapterLink.network(address: "").address {
        didSet {
            UserDefaults.standard.set(wifiAddress, forKey: "wifiAdapterAddress")
            // Keep pointing at the Wi-Fi adapter while its address is being edited.
            if case .network = selectedLink, selectedAdapterID != wifiAdapterID { selectedAdapterID = wifiAdapterID }
        }
    }
    var obdInfo: OBDInfo?
    var obdSession: OBDSession?
    @ObservationIgnored private var selectionReady = false
    var passiveCANProfile: PassiveCANProfile = .standardOBD {
        didSet {
            UserDefaults.standard.set(passiveCANProfile.rawValue, forKey: PassiveCANProfile.preferenceKey)
            if passiveCANProfile != oldValue && selectedAdapterID == Self.nativeOpenPortID { reloadAdapterSelection() }
        }
    }
    var activePassiveProfile: PassiveCANProfile?
    @ObservationIgnored var passiveDashboardTask: Task<Void, Never>?
    @ObservationIgnored var mixedCANTransport: J2534DiagnosticTransport?
    var comparisonCANFrames: [UInt32: CANFrame] = [:]
    /// Something worth knowing about the car's answers (values it does not report), shown on the dashboard.
    var obdNotice: String?
    /// Command line remote control (developer): the control socket, and whether raw requests paused live polling.
    @ObservationIgnored var remoteServer: RemoteServer?
    var remoteHold = false
    /// Experimental: Mode 22 extended values (AVCS, knock and more) on cars that answer them.
    var extendedValuesOn: Bool = UserDefaults.standard.bool(forKey: "extendedValues") {
        didSet {
            UserDefaults.standard.set(extendedValuesOn, forKey: "extendedValues")
            applyOBDParameters()
            if extendedValuesOn && connection.isConnected && mode == .obd && obdSession?.client.allowsAutomaticProbing == true {
                Task { await discoverExtendedValues() }
            }
        }
    }
    /// IDs of the extended values this car answered, and a sentence about how the search went.
    var extendedIDs: Set<String> = []
    /// Everything the search found: also the ECU's ROM ID and the values the car lists that have no name yet.
    var extendedDiscovery: ExtendedDiscovery?
    var extendedState: String?
    var extendedSearching = false
    /// Names of adapters seen while scanning, by identifier.
    var rememberedAdapterNames: [String: String] = [:]
    /// Reading and editing a ROM is advanced and risky, so the ROM Editor is hidden until the user
    /// turns this on and accepts the warning. Off by default; only set true after the warning is shown.
    var advancedMode: Bool = UserDefaults.standard.bool(forKey: "advancedMode") {
        didSet {
            UserDefaults.standard.set(advancedMode, forKey: "advancedMode")
            if !advancedMode && section == .rom { section = .dashboard }
        }
    }
    /// Presents the Advanced-mode warning that must be accepted before it turns on.
    var showAdvancedDisclaimer = false

    // MARK: Reading a ROM from the car (advanced, OBD-II + STN adapter only)
    /// Whether the connected OBD-II adapter is an STN chip (OBDLink EX). nil until it has been checked.
    /// Only an STN adapter can read a ROM; a plain ELM327 clone cannot do the ISO-TP transfer reliably.
    var obdAdapterIsSTN: Bool?
    /// True while the adapter type is being probed.
    var checkingAdapterType = false
    /// True while a ROM read is running.
    var romReadInProgress = false
    /// 0...1 progress of the running read (it reads about 1 MB slowly).
    var romReadProgress: Double = 0
    /// A short line about what the read is doing, or how it ended.
    var romReadStatus: String?
    /// Set when the last read failed, for red styling; nil on success or while running.
    var romReadError: String?
    /// Lets the ROM read be stopped from the UI while it runs on the adapter's queue.
    @ObservationIgnored let romReadCancel = CancelFlag()

    var remoteControlOn: Bool = UserDefaults.standard.bool(forKey: "remoteControl") {
        didSet {
            UserDefaults.standard.set(remoteControlOn, forKey: "remoteControl")
            applyRemoteControl()
        }
    }
    @ObservationIgnored var simulatedELM: SimulatedELM?
    @ObservationIgnored let bleScanner = BLEScanner()
    /// Set while a whole selection is swapped (a mode change), so half of it is never saved.
    @ObservationIgnored var suppressPersist = false

    // MARK: Wideband gauge
    /// A separate AEM wideband gauge on its own serial port, logged next to the car's values (experimental).
    var widebandOn: Bool = UserDefaults.standard.bool(forKey: "widebandOn") {
        didSet {
            UserDefaults.standard.set(widebandOn, forKey: "widebandOn")
            widebandSettingChanged()
        }
    }
    /// The serial port the gauge's output wire is on.
    var widebandPortID: String? = UserDefaults.standard.string(forKey: "widebandPort") {
        didSet {
            UserDefaults.standard.set(widebandPortID, forKey: "widebandPort")
            if connection.isConnected { startWideband() }
        }
    }
    /// The troubleshooting tests read the mixture from the gauge instead of the car's own A/F sensor.
    var testsUseWideband: Bool = UserDefaults.standard.bool(forKey: "testsUseWideband") {
        didSet { UserDefaults.standard.set(testsUseWideband, forKey: "testsUseWideband") }
    }
    /// What the gauge's listener is doing. nil while it is not running.
    var widebandState: WidebandReader.State?
    @ObservationIgnored var widebandReader: WidebandReader?
    @ObservationIgnored var simulatedWideband: SimulatedWideband?
    /// The simulated engine of the demo car that is connected, in either mode.
    var demoWorld: DemoWorld? { demoECU?.world ?? simulatedELM?.world }

    // MARK: Updates
    /// A newer release on GitHub: shows the update popup.
    var updateOffer: UpdateRelease?
    var checkingForUpdates = false
    /// On unless turned off, in Settings or with `-autoUpdateCheck NO`.
    var autoUpdateCheck: Bool = UserDefaults.standard.object(forKey: "autoUpdateCheck") == nil || UserDefaults.standard.bool(forKey: "autoUpdateCheck") {
        didSet { UserDefaults.standard.set(autoUpdateCheck, forKey: "autoUpdateCheck") }
    }

    // MARK: Definitions
    var definitions: LoggerDefinitions?
    var definitionsError: String?
    /// Parameters valid for the connected ECU (every parameter while offline).
    var parameters: [ParameterDefinition] = []
    var parametersByID: [String: ParameterDefinition] = [:]
    var codeDefinitions: [DiagnosticCodeDefinition] = []
    var ssm4LoggerReads: [String: SSM4FactoryRead] = [:]
    var groupFactoryReads = UserDefaults.standard.bool(forKey: "groupFactoryReads") {
        didSet {
            UserDefaults.standard.set(groupFactoryReads, forKey: "groupFactoryReads")
            selectionChanged()
        }
    }

    // MARK: Selection (persisted)
    var loggedIDs: Set<String> = [] { didSet { persistSelection(); selectionChanged() } }
    var dashboardIDs: [String] = [] { didSet { persistSelection(); selectionChanged() } }
    var unitChoice: [String: String] = [:] {
        didSet {
            persistSelection()
            forgetLive(Set(oldValue.keys).union(unitChoice.keys).filter { oldValue[$0] != unitChoice[$0] })
            selectionChanged()
        }
    }
    /// Style and size per dashboard gauge, keyed by parameter ID.
    var tileConfigs: [String: TileConfig] = [:] {
        didSet {
            guard !suppressPersist, let data = try? JSONEncoder().encode(tileConfigs) else { return }
            UserDefaults.standard.set(data, forKey: "tileConfigs" + selectionSuffix)
        }
    }
    /// Pressures in kPa, bar or psi whatever the units setting says.
    var pressureUnit: PressureUnit = PressureUnit(rawValue: UserDefaults.standard.string(forKey: "pressureUnit") ?? "") ?? .automatic {
        didSet { UserDefaults.standard.set(pressureUnit.rawValue, forKey: "pressureUnit"); forgetLive(); selectionChanged() }
    }
    var unitSystem: UnitSystem = .metric {
        didSet { UserDefaults.standard.set(unitSystem.rawValue, forKey: "unitSystem"); forgetLive(); selectionChanged() }
    }

    // MARK: Live data
    var latest: [String: Double] = [:]
    /// Actual acquisition times; cached readings keep their original time.
    var latestMeasurementTimes: [String: Date] = [:]
    var history: [String: [ChartPoint]] = [:]
    var extremes: [String: ClosedRange<Double>] = [:]
    var samplesPerSecond: Double = 0
    var lastRoundTrip: TimeInterval = 0
    var pollError: String?
    var diagnosticPollingPaused = false
    private var sampleCounter = 0
    private var pointCounter = 0
    private var rateWindow: [Date] = []
    /// Counts the sets of values asked from the car. A sample or an error that was already on its way when
    /// the set changed or the connection ended carries the old number and is dropped: its values are in the
    /// old set's units (a test's first row would read 190 °F as 190 °C), and its error belongs to a
    /// connection that is gone.
    @ObservationIgnored var pollEpoch = 0
    private var liveStart = Date()
    var monitorElapsed: TimeInterval { max(0, Date().timeIntervalSince(liveStart)) }
    private var restartTask: Task<Void, Never>?

    // MARK: Recording
    var isRecording = false
    var recordingURL: URL?
    var recordingStart: Date?
    var recordedRows = 0
    @ObservationIgnored var passiveRecordingStartUptime: TimeInterval?
    @ObservationIgnored private var recordedIDs: Set<String> = []
    private var writer: CSVLogWriter?
    private var mixedCapture: OpenPortMixedCapture?
    private var moduleRecordingCancellation: ForesterSJReadCapture.Cancellation?
    var isRecordingMixedCAN: Bool { mixedCapture != nil && isRecording }
    var moduleRecordingInProgress: Bool { moduleRecordingCancellation != nil }
    /// Parameter and units of each column of the file being recorded.
    var recordedColumnKeys: [String] { writer?.columns.map { $0.id + $0.conversion.units } ?? [] }
    var logsFolder: URL {
        didSet { UserDefaults.standard.set(logsFolder.path, forKey: "logsFolder") }
    }

    // MARK: Trouble codes
    enum CodeReadState: Equatable { case idle, reading, read(Date), failed(String) }
    var currentCodes: [DiagnosticCodeDefinition] = []
    var memorizedCodes: [DiagnosticCodeDefinition] = []
    var codeReadState: CodeReadState = .idle
    var clearState: String?

    // MARK: Console
    var consoleLines: [ConsoleLine] = []
    var consoleCapturesTraffic = true
    private var consoleCounter = 0

    init() {
        let info = Bundle.main.infoDictionary
        DiagnosticLog.shared.startSession(appVersion: About.version ?? "dev",
                                          build: info?["CFBundleVersion"] as? String ?? Desktop.computer)
        // After a crash: no automatic connecting or Bluetooth scanning this once, in case that was the cause.
        let safeStart = DiagnosticLog.shared.previousSessionEndedUnexpectedly
        showCrashPrompt = safeStart
        let defaults = UserDefaults.standard
        logsFolder = defaults.string(forKey: "logsFolder").map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("SubieScope Logs")
        unitSystem = UnitSystem(rawValue: defaults.string(forKey: "unitSystem") ?? "") ?? .metric
        var savedAdapter = defaults.string(forKey: "selectedAdapter")
        // Start a new macOS configuration with OpenPort. Keep existing connection choices.
        if defaults.object(forKey: "setupWizardDone") == nil {
            let existingUser = ["cableSetupSeen", "dashboardIDs", "selectedPort"].contains { defaults.object(forKey: $0) != nil }
            if existingUser {
                defaults.set(true, forKey: "setupWizardDone")
                if !ConnectionMode.hasChosen { mode = .ssm }
            } else if Self.nativeOpenPortAvailable && !ConnectionMode.hasChosen && savedAdapter == nil {
                mode = .obd
                savedAdapter = Self.nativeOpenPortID
                defaults.set(ConnectionMode.obd.rawValue, forKey: "connectionMode")
                defaults.set(savedAdapter, forKey: "selectedAdapter")
                defaults.set(true, forKey: "setupWizardDone")
            }
        }
        selectedPortID = defaults.string(forKey: "selectedPort")
        let legacyPassiveAdapter = savedAdapter == Self.passiveOpenPortID
        passiveCANProfile = PassiveCANProfile.restore(from: defaults, legacyPassiveAdapter: legacyPassiveAdapter)
        if legacyPassiveAdapter {
            defaults.set(Self.nativeOpenPortID, forKey: "selectedAdapter")
            selectedAdapterID = Self.nativeOpenPortID
        } else {
            selectedAdapterID = savedAdapter
        }
        restoreSelection()
        selectionReady = true
        if case .network = selectedLink, let address = selectedLink?.address { wifiAddress = address }
        loadDefinitions()
        if definitions == nil && mode == .ssm {
            Task { await downloadDefinitions() }
        }
        refreshPorts()
        if mode == .obd && selectedAdapterKind == .bluetooth && !safeStart { startBLEScan() }
        #if os(macOS)
        // A normal launch reopens the workspace offline. Keep explicit automation
        // launches (e.g. a simulated cable with -autoConnect YES) supported.
        let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        let connectOnLaunch = arguments["autoConnect"] != nil && autoConnect
        #else
        let connectOnLaunch = autoConnect
        #endif
        applyRemoteControl()
        applyDefaultSelection()
        let requestedSection = defaults.string(forKey: "section").flatMap(AppSection.init(rawValue:))
        #if os(macOS)
        let explicitSection = (arguments["section"] as? String).flatMap(AppSection.init(rawValue:))
        let previousSection = diagnosticWorkspace.navigation.section.flatMap(AppSection.init(rawValue:))
        if explicitSection != nil { diagnosticWorkspace.closeSnapshot() }
        section = explicitSection ?? previousSection ?? requestedSection ?? .dashboard
        if section == .rom && !advancedMode { section = .dashboard }
        diagnosticWorkspace.navigation.section = section.rawValue
        diagnosticWorkspace.restore()
        #else
        section = requestedSection ?? .dashboard
        if section == .rom && !advancedMode { section = .dashboard }
        #endif
        // Demo only: start with a simulated fault (e.g. -demoFault vacuumLeak).
        if let raw = defaults.string(forKey: "demoFault"), let fault = DemoFault(rawValue: raw) { demoFault = fault }
        if connectOnLaunch && !safeStart && !(mode == .obd && selectedAdapterKind == .openPort)
            && (mode == .obd ? selectedAdapterID != nil : selectedPortID != nil) {
            Task { await connect() }
        } else if !defaults.bool(forKey: "setupWizardDone") {
            showWizard = true
        }
        checkForUpdatesAtLaunch()
    }

    /// Shown on first launch and from the Car menu.
    var showCableSetup = false

    var autoConnect: Bool = UserDefaults.standard.bool(forKey: "autoConnect") {
        didSet { UserDefaults.standard.set(autoConnect, forKey: "autoConnect") }
    }

    // MARK: Definitions

    func loadDefinitions(from url: URL? = nil) {
        do {
            let defs: LoggerDefinitions
            if let url {
                defs = try LoggerDefinitions.load(url: url)
                UserDefaults.standard.set(url.path, forKey: "customDefinitions")
            } else if let custom = UserDefaults.standard.string(forKey: "customDefinitions"),
                      FileManager.default.fileExists(atPath: custom) {
                defs = try LoggerDefinitions.load(url: URL(fileURLWithPath: custom))
            } else {
                defs = try LoggerDefinitions.bundled()
            }
            definitions = defs
            definitionsError = nil
            applyParameters()
        } catch {
            definitionsError = error.localizedDescription
        }
    }

    var downloadingDefinitions = false

    /// First launch: fetch RomRaider's definitions (not shipped with the app).
    func downloadDefinitions() async {
        guard !downloadingDefinitions else { return }
        downloadingDefinitions = true
        defer { downloadingDefinitions = false }
        do {
            try await DefinitionsStore.download()
            loadDefinitions()
            applyDefaultSelection()
            log("Downloaded the RomRaider parameter definitions")
        } catch {
            definitionsError = "Could not download the parameter definitions: \(error.localizedDescription). Check the internet connection and try again, or choose a RomRaider logger XML in Settings."
        }
    }

    func useBundledDefinitions() {
        UserDefaults.standard.removeObject(forKey: "customDefinitions")
        loadDefinitions()
    }

    /// The parameters to offer: RomRaider's for the connected ECU in SSM mode, standard OBD-II ones in OBD mode.
    func applyParameters() {
        mode == .obd ? applyOBDParameters() : applyDefinitions()
    }

    private func applyDefinitions() {
        guard let definitions else {
            // Not downloaded yet: nothing to offer, rather than the other connection type's values.
            parameters = []
            parametersByID = [:]
            codeDefinitions = []
            return
        }
        let set = definitions.parameterSet(for: identity)
        let list = set.parameters + widebandParameters
        parameters = list
        parametersByID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        codeDefinitions = set.diagnosticCodes
    }

    /// The standard gauges and logged values, when nothing usable is saved: nothing at all, or only values
    /// this connection type does not have (saved once when the definitions were not there yet).
    func applyDefaultSelection() {
        guard selectedForesterProfile == nil, !parameters.isEmpty else { return }   // nothing to choose from yet; this runs again when there is
        let known: (String) -> Bool = { id in
            self.parametersByID[id] != nil || (self.definitions != nil && self.equivalentID(for: id) != nil)
        }
        if !dashboardIDs.contains(where: known) {
            if !tileConfigs.keys.contains(where: known) { tileConfigs = [:] }
            dashboardIDs = defaultDashboard()
            applyDefaultTileConfigs()
        }
        if !loggedIDs.contains(where: known) { loggedIDs = Set(defaultLogged()) }
    }

    /// A varied first-run layout, so the gauge styles are visible from the start.
    func applyDefaultTileConfigs() {
        guard tileConfigs.isEmpty else { return }
        let layout: [(String, GaugeStyle, TileSize)] = mode == .obd ? [
            ("Engine Speed", .dial, .large), ("Manifold Relative Pressure", .dial, .large),
            ("Vehicle Speed", .digital, .small), ("Calculated Engine Load", .bar, .small),
            ("Short Term Fuel Trim Bank 1", .bar, .small), ("Long Term Fuel Trim Bank 1", .bar, .small),
            ("Ignition Total Timing", .graph, .wide), ("Coolant Temperature", .dial, .small),
            ("Intake Air Temperature", .dial, .small), ("Throttle Opening Angle", .bar, .wide),
        ] : [
            ("Engine Speed", .dial, .large), ("Manifold Relative Pressure", .dial, .large),
            ("A/F Sensor #1", .digital, .small), ("IAM", .digital, .small),
            ("Feedback Knock Correction", .bar, .small), ("Fine Learning Knock Correction", .bar, .small),
            ("Ignition Total Timing", .graph, .wide), ("Coolant Temperature", .dial, .small),
            ("Intake Air Temperature", .dial, .small), ("Throttle Opening Angle", .bar, .wide),
        ]
        var configs: [String: TileConfig] = [:]
        for (concept, style, size) in layout {
            if let p = resolve(concept) { configs[p.id] = TileConfig(style: style, size: size) }
        }
        tileConfigs = configs
    }

    func defaultDashboard() -> [String] {
        if mode == .obd {
            let wanted = ["Engine Speed", "Manifold Relative Pressure", "Vehicle Speed", "Calculated Engine Load",
                          "Short Term Fuel Trim Bank 1", "Long Term Fuel Trim Bank 1", "Ignition Total Timing",
                          "Coolant Temperature", "Intake Air Temperature", "Throttle Opening Angle"]
            return wanted.compactMap { resolve($0)?.id }
        }
        let wanted = ["Engine Speed", "Manifold Relative Pressure", "A/F Sensor #1", "Feedback Knock Correction",
                      "Fine Learning Knock Correction", "IAM", "Ignition Total Timing", "Coolant Temperature",
                      "Intake Air Temperature", "Throttle Opening Angle"]
        return wanted.compactMap { resolve($0)?.id }
    }

    func defaultLogged() -> [String] {
        if mode == .obd {
            let extra = ["Mass Airflow", "A/F Sensor #1", "Battery Voltage", "Absolute Engine Load", "Accelerator Pedal Angle",
                         "Commanded Lambda", "Engine Oil Temperature"]
            return defaultDashboard() + extra.compactMap { resolve($0)?.id } + widebandParameters.map(\.id)
        }
        let extra = ["Vehicle Speed", "Engine Load (Relative)", "Mass Airflow", "A/F Correction #1", "A/F Learning #1",
                     "Knock Correction Advance", "Primary Wastegate Duty Cycle", "Fuel Injector #1 Pulse Width",
                     "Accelerator Pedal Angle", "Gear Position", "Target Boost"]
        return defaultDashboard() + extra.compactMap { resolve($0)?.id } + widebandParameters.map(\.id)
    }

    /// Several definitions exist for the same value (for 16-bit vs 32-bit ECUs, or
    /// 1 vs 4 byte versions). These are tried in order.
    static let preferredVariants: [String: [String]] = [
        "feedback knock correction": ["Feedback Knock Correction (4-byte)*", "Feedback Knock Correction*", "Feedback Knock Correction (1-byte)**"],
        "fine learning knock correction": ["Fine Learning Knock Correction (4-byte)*", "Fine Learning Knock Correction*",
                                           "Fine Learning Knock Correction (1-byte)**", "Fine Learning Knock Correction"],
        "iam": ["IAM (4-byte)*", "IAM*", "IAM (1-byte)**", "IAM"],
        "knock correction advance": ["Knock Correction Advance (4-byte)*", "Knock Correction Advance"],
        "target boost": ["Target Boost Relative (4-byte)*", "Target Boost (4-byte)*", "Target Boost (2-byte)**", "Target Boost*"],
    ]

    /// "Feedback Knock Correction (4-byte)*" -> "feedback knock correction"
    static func baseName(_ name: String) -> String {
        var n = name.replacingOccurrences(of: "*", with: "")
        if let r = n.range(of: #"\s*\((1|2|4)-byte\)"#, options: [.regularExpression, .caseInsensitive]) {
            n.removeSubrange(r)
        }
        return n.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// The best available parameter for a concept such as "IAM" or "Engine Speed".
    func resolve(_ concept: String) -> ParameterDefinition? {
        let key = Self.baseName(concept)
        for name in Self.preferredVariants[key] ?? [] {
            if let p = parameters.first(where: { $0.name == name }) { return p }
        }
        return parameters.first { Self.baseName($0.name) == key } ?? bestMatch(for: concept)
    }

    func tileConfig(for id: String) -> TileConfig {
        tileConfigs[id] ?? tileConfigs[dashboardIDs.first { equivalentID(for: $0) == id } ?? ""] ?? TileConfig()
    }

    func setTileStyle(_ id: String, _ style: GaugeStyle) {
        var c = tileConfig(for: id)
        c.style = style
        tileConfigs[id] = c
    }

    func setTileSize(_ id: String, _ size: TileSize) {
        var c = tileConfig(for: id)
        c.size = size
        tileConfigs[id] = c
    }

    /// Moves a gauge in front of another one (drag and drop).
    func moveTile(_ id: String, before target: String) {
        guard id != target else { return }
        let source = dashboardIDs.contains(id) ? id : (dashboardIDs.first { equivalentID(for: $0) == id } ?? id)
        let destination = dashboardIDs.contains(target) ? target : (dashboardIDs.first { equivalentID(for: $0) == target } ?? target)
        guard let from = dashboardIDs.firstIndex(of: source) else { return }
        var ids = dashboardIDs
        ids.remove(at: from)
        let to = ids.firstIndex(of: destination) ?? ids.count
        ids.insert(source, at: to)
        dashboardIDs = ids
    }

    /// A parameter in the current set that measures the same thing as `id` (same
    /// name apart from RomRaider's 1/2/4-byte variant markers).
    func equivalentID(for id: String) -> String? {
        if let mapped = broadcastChannel(for: id), parametersByID[mapped.id] != nil { return mapped.id }
        guard let name = allDefinitionNames[id] else { return nil }
        let key = Self.baseName(name)
        return parameters.first { Self.baseName($0.name) == key }?.id
    }

    @ObservationIgnored private lazy var allDefinitionNames: [String: String] = {
        let everything = definitions?.parameterSet(for: nil).parameters ?? []
        return Dictionary(everything.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    }()

    /// After connecting, swaps saved parameter IDs this ECU does not have for a
    /// same-named variant it does have (e.g. E10 -> E39 for Feedback Knock Correction).
    private func remapSelections() {
        guard identity != nil, let definitions else { return }
        let everything = definitions.parameterSet(for: nil).parameters
        let names = Dictionary(everything.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        func remap(_ id: String) -> String {
            if parametersByID[id] != nil { return id }
            guard let name = names[id], let replacement = resolve(name) else { return id }
            return replacement.id
        }
        let newDashboard = dashboardIDs.map(remap).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let newLogged = Set(loggedIDs.map(remap))
        if newDashboard != dashboardIDs { dashboardIDs = newDashboard }
        if newLogged != loggedIDs { loggedIDs = newLogged }
    }

    /// Finds a parameter by name, preferring an exact match, then a prefix match.
    func bestMatch(for name: String) -> ParameterDefinition? {
        let lower = name.lowercased()
        return parameters.first { $0.name.lowercased() == lower }
            ?? parameters.first { $0.name.lowercased().hasPrefix(lower) }
            ?? parameters.first { $0.name.lowercased().contains(lower) }
    }

    func conversion(for parameter: ParameterDefinition) -> Conversion? {
        if isPlayingBack, let playback, let i = playback.parameters.firstIndex(where: { $0.id == parameter.id }) {
            return playback.conversions[i]
        }
        if let chosen = unitChoice[parameter.id], let c = parameter.conversions.first(where: { $0.units == chosen }) {
            return c
        }
        return Self.preferredConversion(parameter.conversions, system: unitSystem, pressure: pressureUnit)
    }

    /// The metric definition file lists metric units first, so metric uses the
    /// file's default and imperial looks for an imperial unit by exact name.
    static func preferredConversion(_ conversions: [Conversion], system: UnitSystem, pressure: PressureUnit = .automatic) -> Conversion? {
        // A chosen pressure unit wins for every parameter that is a pressure; other values follow the units setting.
        if let chosen = pressure.choose(from: conversions) { return chosen }
        guard system == .imperial else { return conversions.first }
        let imperial: Set<String> = ["f", "°f", "psi", "psi relative", "psi absolute", "psi relative sea level", "mph",
                                     "miles", "lb/min", "lbs/min", "inhg", "ft-lb", "lbf-ft", "gal/hr", "mpg"]
        return conversions.first { imperial.contains($0.units.lowercased()) } ?? conversions.first
    }

    private var selectionSuffix: String {
        mode.keySuffix + (selectedForesterProfile == nil ? "" : PassiveCANProfile.foresterLayoutSuffix)
    }

    private func persistSelection() {
        guard selectionReady, !suppressPersist else { return }
        let d = UserDefaults.standard
        d.set(Array(loggedIDs).sorted(), forKey: "loggedIDs" + selectionSuffix)
        d.set(dashboardIDs, forKey: "dashboardIDs" + selectionSuffix)
        d.set(unitChoice, forKey: "unitChoice" + selectionSuffix)
    }

    private func reloadAdapterSelection() {
        guard selectionReady, !suppressPersist, mode == .obd, !connection.isConnected, connection != .connecting else { return }
        restoreSelection()
        if !isPlayingBack { applyOBDParameters(); applyDefaultSelection(); resetLive() }
    }

    func restoreSelection() {
        let previous = suppressPersist
        suppressPersist = true
        defer { suppressPersist = previous }
        let d = UserDefaults.standard
        let suffix = selectionSuffix
        let channels = selectedForesterProfile == nil ? [] : PassiveCANChannel.originalThermalLayout
        let defaults = channels.map(\.id)
        func canonical(_ id: String) -> String { broadcastChannel(for: id)?.id ?? id }
        loggedIDs = Set((d.stringArray(forKey: "loggedIDs" + suffix) ?? defaults).map(canonical))
        let dashboardKey = "dashboardIDs" + suffix
        var seen = Set<String>()
        var dashboard = (d.stringArray(forKey: dashboardKey) ?? defaults).map(canonical).filter { seen.insert($0).inserted }
        let cvtMigrationKey = "dashboardCVTGaugesAdded" + suffix
        if selectedForesterProfile == .foresterSJ && !d.bool(forKey: cvtMigrationKey) {
            let cvtIDs = [PassiveCANChannel.cvtf.id, PassiveCANChannel.cvtGear.id]
            dashboard.append(contentsOf: cvtIDs.filter { seen.insert($0).inserted })
            d.set(dashboard, forKey: dashboardKey)
            d.set(true, forKey: cvtMigrationKey)
        }
        dashboardIDs = dashboard
        unitChoice = d.dictionary(forKey: "unitChoice" + suffix) as? [String: String] ?? [:]
        tileConfigs = d.data(forKey: "tileConfigs" + suffix).flatMap { try? JSONDecoder().decode([String: TileConfig].self, from: $0) }
            ?? Dictionary(uniqueKeysWithValues: channels.filter { !$0.isSwitch }.map { ($0.id, TileConfig(style: .needle, size: .small)) })
        for id in Set(unitChoice.keys).union(tileConfigs.keys) {
            let mapped = canonical(id)
            if mapped != id {
                let units = unitChoice.removeValue(forKey: id)
                let config = tileConfigs.removeValue(forKey: id)
                if unitChoice[mapped] == nil {
                    unitChoice[mapped] = units.map { ["F", "C"].contains($0) ? "°" + $0 : $0 }
                }
                if tileConfigs[mapped] == nil { tileConfigs[mapped] = config }
            }
        }
    }

    // MARK: Ports

    /// USB cables with a known chip, including ones still waiting for a driver.
    var cables: [USBCable] = []

    func refreshPorts() {
        ports = SerialPortList.available()
        cables = CableScanner.scan()
        let valid = Set(ports.map(\.path)).union([Self.demoPortID])
        // A Tactrix OpenPort is only picked by itself while its support is turned on in Settings.
        let usable = ports.filter { openPortOn || !$0.isOpenPort }
        if selectedPortID == nil || !valid.contains(selectedPortID!) || (!openPortOn && isOpenPort(selectedPortID)) {
            selectedPortID = usable.first(where: { $0.isFTDI })?.path ?? usable.first(where: { $0.isOpenPort })?.path
                ?? usable.first(where: { $0.isUSB })?.path ?? usable.first?.path
        }
    }

    /// Whether the port at `path` is a Tactrix OpenPort 2.0.
    func isOpenPort(_ path: String?) -> Bool {
        guard let path, path != Self.demoPortID else { return false }
        // A port plugged in after the last refresh is looked up fresh.
        let port = ports.first { $0.path == path } ?? SerialPortList.available().first { $0.path == path }
        return port?.isOpenPort ?? false
    }

    /// Whether SubieScope can connect through this cable right now.
    func canUse(_ cable: USBCable) -> Bool {
        cable.isUsable(openPortSupport: openPortOn)
    }

    var selectedPortLabel: String {
        if mode == .obd { return selectedAdapterLabel }
        if selectedPortID == Self.demoPortID { return "Demo ECU (simulated)" }
        return ports.first { $0.path == selectedPortID }?.displayName ?? "No cable found"
    }

    // MARK: Connection

    func connect() async {
        trafficLogBudget = 250
        if mode == .obd { await connectOBD(); return }
        guard connection != .connecting, let portID = selectedPortID else {
            if selectedPortID == nil { connection = .failed("No cable found. Plug in the USB cable and press Refresh.") }
            return
        }
        if isOpenPort(portID) && !openPortOn {
            connection = .failed("This cable is a Tactrix OpenPort 2.0. Turn on \"Tactrix OpenPort 2.0 cable\" in Settings first.")
            return
        }
        disconnect()
        let generation = connectionGeneration
        playback?.pause()
        connection = .connecting
        pollError = nil
        var connectingSession: SSMSession?
        do {
            var path = portID
            var throughOpenPort = isOpenPort(portID)
            isDemo = portID == Self.demoPortID
            if isDemo {
                let demo = try DemoECU.make(definitions: definitions)
                demoECU = demo
                path = demo.ecu.devicePath
                // Testing without the cable: -demoCable openport puts a simulated OpenPort in between.
                if UserDefaults.standard.string(forKey: "demoCable") == "openport" {
                    let cable = try SimulatedOpenPort(ecu: demo.ecu)
                    cable.canECU = { demo.answerOverCAN($0) }
                    demoOpenPort = cable
                    path = cable.devicePath
                    throughOpenPort = true
                }
            }
            let overCAN = throughOpenPort && openPortCAN
            let session = SSMSession(portPath: path, openPort: throughOpenPort, overCAN: overCAN)
            connectingSession = session
            session.fastPoll = fastPoll
            session.onRefused = { [weak self, weak session] ids in
                // Not from a connection that has ended since.
                Task { @MainActor in
                    guard let self, let session, generation == self.connectionGeneration, session === self.session else { return }
                    self.ssmValuesRefused(ids)
                }
            }
            if throughOpenPort {
                // The cable's own conversation says the most when something does not work.
                trafficLogBudget = 600
                session.openPort?.log = { [weak self] line in
                    Task { @MainActor in
                        guard let self, generation == self.connectionGeneration else { return }
                        self.logOpenPort(line)
                    }
                }
            }
            session.transport.traffic = { [weak self] direction, bytes in
                Task { @MainActor in
                    guard let self, generation == self.connectionGeneration else { return }
                    self.logTraffic(direction, bytes)
                }
            }
            if let demo = demoECU {
                session.transport.onBreak = { demo.ecu.simulateBreak() }
            }
            self.session = session
            if overCAN {
                log("Opening \(isDemo ? "demo ECU on \(path)" : path) over CAN through a Tactrix OpenPort 2.0 (experimental)")
            } else {
                log("Opening \(isDemo ? "demo ECU on \(path)" : path) at 4800 baud\(throughOpenPort ? " through a Tactrix OpenPort 2.0" : "")")
            }
            let identity = try await session.connect()
            guard generation == connectionGeneration, session === self.session, !Task.isCancelled else {
                session.close()
                return
            }
            self.identity = identity
            log("ECU answered: ECU ID \(identity.ecuID), system ID \(identity.systemIDString), \(identity.capabilities.count) capability bytes")
            if let cable = session.openPort {
                let volts = try? await session.run { _ in try cable.batteryVoltage() }
                guard generation == connectionGeneration, session === self.session else { return }
                log("Tactrix OpenPort firmware \(cable.firmware ?? "?")" + (volts.map { String(format: ", car battery %.1f V", $0) } ?? ""))
            }
            applyDefinitions()
            remapSelections()
            connection = .connected
            resetLive()
            startWideband()
            startPolling()
            await readECUDetails()
            guard generation == connectionGeneration, session === self.session, connection.isConnected else { return }
            await readTroubleCodes()
            guard generation == connectionGeneration, session === self.session, connection.isConnected else { return }
            // Demo and screenshot automation: -startRecipe <id>
            if let id = UserDefaults.standard.string(forKey: "startRecipe"), let recipe = RecipeCatalog.recipe(id: id), recipeRun == nil {
                section = .recipes
                startRecipe(recipe)
            }
        } catch {
            guard generation == connectionGeneration else {
                connectingSession?.close()
                return
            }
            log("Connect failed: \(error.localizedDescription)")
            connection = .failed(error.localizedDescription)
            session?.close()
            session = nil
            demoOpenPort?.stop()
            demoOpenPort = nil
            demoECU?.stop()
            demoECU = nil
        }
    }

    func disconnect() {
        connectionGeneration &+= 1
        pollEpoch += 1
        restartTask?.cancel()
        restartTask = nil
        romReadCancel.cancel()
        romReadInProgress = false
        checkingAdapterType = false
        if let passiveDashboardTask {
            passiveDashboardTask.cancel()
            self.passiveDashboardTask = nil
            activePassiveProfile = nil
            applyOBDParameters()
            resetLive()
        }
        stopRecording()
        session?.stopPolling()
        session?.close()
        session = nil
        demoOpenPort?.stop()
        demoOpenPort = nil
        demoECU?.stop()
        demoECU = nil
        closeOBD()
        stopWideband()
        remoteHold = false
        // A test that was running ends with what it has recorded, instead of a step that never moves again.
        if let run = recipeRun, run.isRunning { stopRecipe(analyze: true) }
        if connection == .connected { log("Disconnected") }
        connection = .disconnected
        if codeReadState == .reading { codeReadState = .idle }
        identity = nil
        engineStatus = nil
        showPlaybackIfOpen()
        freezeFrame = nil
        freezeFrameError = nil
        vin = nil
        vinState = "–"
        samplesPerSecond = 0
    }

    /// With a log open and no car connected, the gauges show the log again.
    private func showPlaybackIfOpen() {
        guard playback != nil else { return }
        lastPlaybackRow = -1
        showPlaybackParameters()
        applyPlayback(at: playback?.playhead ?? 0)
    }

    // MARK: Polling

    var polledItems: [PollItem] {
        if let run = recipeRun, run.isRunning { return run.binding.pollItems }
        let ids = activePassiveProfile != nil && !isRecording ? Set(dashboardIDs) : loggedIDs.union(dashboardIDs)
        return parameters.filter { ids.contains($0.id) }.compactMap { p in
            conversion(for: p).map { PollItem(parameter: p, conversion: $0) }
        }
    }

    func selectionChanged() {
        guard connection.isConnected else { return }
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.startPolling()
        }
    }

    func startPolling() {
        if mode == .obd { startOBDPolling(); return }
        guard let session else { return }
        let items = polledItems
        if isRecording { rotateRecordingIfColumnsChanged(items) }
        let choice = unitChoice
        let system = unitSystem
        let pressure = pressureUnit
        pollEpoch += 1
        let epoch = pollEpoch
        // What the ECU refused of the old set of values. If it refuses one of the new set, it says so again.
        obdNotice = nil
        session.startPolling(items: items, allParameters: parametersByID, conversionFor: { p in
            if let units = choice[p.id], let c = p.conversions.first(where: { $0.units == units }) { return c }
            return AppModel.preferredConversion(p.conversions, system: system, pressure: pressure)
        }, onSample: { [weak self] sample in
            Task { @MainActor in
                guard let self, epoch == self.pollEpoch else { return }
                self.ingest(sample)
            }
        }, onError: { [weak self] error, fatal in
            Task { @MainActor in
                guard let self, epoch == self.pollEpoch else { return }
                self.pollFailed(error, fatal: fatal)
            }
        })
    }

    /// After a change of units the lowest and highest value and the line of the last minute are numbers in
    /// the old units: they start again, for the values in `ids` or for all of them. Samples still on their
    /// way are in the old units too, so they are dropped until the car is asked again.
    private func forgetLive(_ ids: [String]? = nil) {
        guard connection.isConnected, ids?.isEmpty != true else { return }
        pollEpoch += 1
        if let ids {
            for id in ids {
                latest[id] = nil
                extremes[id] = nil
                history[id] = nil
                latestMeasurementTimes[id] = nil
            }
        } else {
            latest = [:]
            extremes = [:]
            history = [:]
            latestMeasurementTimes = [:]
        }
    }

    func resetLive() {
        latest = [:]
        latestMeasurementTimes = [:]
        history = [:]
        extremes = [:]
        liveStart = Date()
        rateWindow = []
    }

    func resetExtremes() { extremes = [:] }

    func resetExtremes(for id: String) {
        extremes[id] = latest[id].flatMap { $0.isFinite ? $0...$0 : nil }
    }

    func ingest(_ sample: Sample, diagnostic: Bool = true) {
        var sample = sample
        if activePassiveProfile == nil { addWideband(to: &sample) }
        if diagnostic {
            pollError = nil
            lastRoundTrip = sample.roundTrip
        }
        // A timestamp without a factory value is an explicit unavailable reply, even if the
        // previous measurement is recent. Other channels may simply be awaiting their next poll.
        for id in sample.measurementTimes.keys where sample.values[id] == nil && ssm4LoggerReads[id] != nil {
            sample.values[id] = .nan
        }
        var freshRows: [Date: [String: Double]] = [:]
        for (id, value) in sample.values {
            let measuredAt = sample.measurementTimes[id] ?? sample.time
            if let previous = latestMeasurementTimes[id], measuredAt < previous { continue }
            latest[id] = value.isFinite ? value : nil
            // A calculated sample may carry previously acquired inputs; do not plot them again.
            if latestMeasurementTimes[id] == measuredAt { continue }
            latestMeasurementTimes[id] = measuredAt
            guard value.isFinite else { continue }
            appendLivePoint(id: id, value: value, at: measuredAt)
            if activePassiveProfile != nil, isRecording, recordedIDs.contains(id), let recordingStart, measuredAt >= recordingStart {
                freshRows[measuredAt, default: [:]][id] = value
            }
        }
        if diagnostic {
            rateWindow.append(sample.time)
            rateWindow.removeAll { sample.time.timeIntervalSince($0) > 3 }
            if let first = rateWindow.first, rateWindow.count > 1 {
                samplesPerSecond = Double(rateWindow.count - 1) / max(0.001, sample.time.timeIntervalSince(first))
            }
        }
        if let writer {
            if activePassiveProfile != nil {
                for time in freshRows.keys.sorted() { writer.append(time: time, values: freshRows[time] ?? [:]) }
            } else {
                writer.append(time: sample.time, values: sample.values)
            }
            recordedRows = writer.rowCount
        }
        if let run = recipeRun, run.isRunning, run.ingest(sample) {
            recipeStepChanged(run)
        }
    }

    func appendLivePoint(id: String, value: Double, at measuredAt: Date) {
        let t = measuredAt.timeIntervalSince(liveStart)
        pointCounter += 1
        history[id, default: []].append(ChartPoint(id: pointCounter, t: t, value: value))
        if let series = history[id], let first = series.first, t - first.t > Self.historySeconds,
           let firstFresh = series.firstIndex(where: { t - $0.t <= Self.historySeconds }) {
            history[id]?.removeFirst(firstFresh)
        }
        if extremes[id]?.contains(value) != true {
            let range = extremes[id]
            extremes[id] = min(range?.lowerBound ?? value, value)...max(range?.upperBound ?? value, value)
        }
    }

    func pollFailed(_ error: Error, fatal: Bool) {
        pollError = error.localizedDescription
        log("Poll error: \(error.localizedDescription)")
        if fatal {
            if codeReadState == .reading { codeReadState = .failed(error.localizedDescription) }
            connectionGeneration &+= 1
            pollEpoch += 1
            restartTask?.cancel()
            restartTask = nil
            romReadCancel.cancel()
            romReadInProgress = false
            if activePassiveProfile != nil {
                passiveDashboardTask?.cancel()
                passiveDashboardTask = nil
                activePassiveProfile = nil
                resetLive()
            }
            stopRecording(fault: error.localizedDescription)
            let source = mode == .obd ? "adapter" : "ECU"
            connection = .failed(error: error, message: "Lost contact with the \(source): \(error.localizedDescription)")
            session?.close()
            session = nil
            closeOBD()
            stopWideband()
            // A test that was running ends here with what it has recorded, and an open log gets the gauges back.
            if let run = recipeRun, run.isRunning { stopRecipe(analyze: true) }
            showPlaybackIfOpen()
        }
    }

    // MARK: Recording

    func toggleRecording() {
        if let moduleRecordingCancellation {
            moduleRecordingCancellation.cancel()
            return
        }
        isRecording ? stopRecording() : startRecording()
    }

    var recordingColumns: [CSVLogWriter.Column] {
        if activePassiveProfile != nil {
            return parameters.filter { loggedIDs.contains($0.id) }.compactMap { p in
                if let channel = broadcastChannel(for: p.id) { return channel.observationColumn }
                return conversion(for: p).map { CSVLogWriter.Column(id: p.id, title: p.name, conversion: $0) }
            }
        }
        return polledItems.filter { loggedIDs.contains($0.parameter.id) }.map {
            CSVLogWriter.Column(id: $0.parameter.id, title: $0.parameter.name, conversion: $0.conversion)
        }
    }

    var canStartRecording: Bool {
        connection.isConnected && !moduleRecordingInProgress && (mixedCANTransport != nil || !recordingColumns.isEmpty)
    }

    func startRecording() {
        guard canStartRecording, !isRecording else { return }
        do {
            try beginRecording(columns: recordingColumns, prefix: "openport")
        } catch {
            pollError = "Could not create log file: \(error.localizedDescription)"
        }
    }

    var canPrepareModuleRecording: Bool {
        connection.isConnected && activePassiveProfile == .foresterSJ && mixedCANTransport?.isOpen == true &&
            !moduleRecordingInProgress && !isRecording
    }

    func prepareModuleRecording(_ cancellation: ForesterSJReadCapture.Cancellation) throws {
        guard canPrepareModuleRecording, let session = obdSession else {
            throw DiagnosticTransportError.unavailable("An idle Forester SJ OpenPort session is required.")
        }
        moduleRecordingCancellation = cancellation
        restartTask?.cancel()
        pollEpoch += 1
        session.stopPolling()
    }

    /// The caller waits on the session queue after prepare, so the capture starts
    /// after the previous dashboard exchange and before the selected read set.
    func startModuleRecording(_ cancellation: ForesterSJReadCapture.Cancellation) throws -> OpenPortMixedCapture {
        guard moduleRecordingCancellation === cancellation, connection.isConnected,
              mixedCANTransport?.isOpen == true, !isRecording else { throw CancellationError() }
        try beginRecording(columns: [], prefix: "module-reads")
        guard let mixedCapture else { throw DiagnosticTransportError.disconnected }
        return mixedCapture
    }

    func finishModuleRecording(_ cancellation: ForesterSJReadCapture.Cancellation, fault: String?) throws {
        guard moduleRecordingCancellation === cancellation else { return }
        defer {
            moduleRecordingCancellation = nil
            if !diagnosticPollingPaused { selectionChanged() }
        }
        try finishRecording(fault: fault)
    }

    private func beginRecording(columns: [CSVLogWriter.Column], prefix: String) throws {
        let start = Date()
        let mixed = mixedCANTransport != nil
        let filename: String
        if mixed {
            let dated = CSVLogWriter.defaultFileName(date: start, prefix: prefix).dropLast(4)
            filename = "\(dated)_\(UUID().uuidString.prefix(8)).csv"
        } else {
            filename = CSVLogWriter.defaultFileName()
        }

        let url = logsFolder.appendingPathComponent(filename)
        do {
            if let mixedCANTransport {
                mixedCapture = try mixedCANTransport.startMixedCapture(at: url.deletingPathExtension())
            }
            writer = columns.isEmpty ? nil : try CSVLogWriter(url: url, columns: columns, startTime: mixedCapture?.startedAt,
                                                             observationRows: mixed)
        } catch {
            if mixedCapture != nil {
                try? mixedCANTransport?.stopMixedCapture(fault: error.localizedDescription)
                mixedCapture = nil
            }
            throw error
        }
        recordedIDs = Set(columns.map(\.id))
        passiveRecordingStartUptime = mixedCapture?.startUptime
        recordingURL = writer?.url ?? mixedCapture?.framesURL
        recordingStart = mixedCapture?.startedAt ?? start
        recordedRows = 0
        isRecording = true
        if mixed && !moduleRecordingInProgress { selectionChanged() }
        log("Recording to \(recordingURL?.path ?? url.path)")
    }

    func stopRecording(fault: String? = nil) {
        moduleRecordingCancellation?.cancel()
        do { try finishRecording(fault: fault) }
        catch { pollError = "Could not finish the CAN capture: \(error.localizedDescription)" }
    }

    private func finishRecording(fault: String?) throws {
        guard isRecording else { return }
        writer?.close()
        writer = nil
        defer {
            mixedCapture = nil
            recordedIDs = []
            passiveRecordingStartUptime = nil
            isRecording = false
            if activePassiveProfile != nil && !moduleRecordingInProgress { selectionChanged() }
        }
        try mixedCANTransport?.stopMixedCapture(fault: fault)
        log("Saved \(recordedRows) rows to \(recordingURL?.lastPathComponent ?? "log")")
    }

    @discardableResult
    func markCANRecording(_ name: String) -> Bool {
        guard let mixedCapture else { return false }
        do {
            try mixedCapture.mark(name)
            return true
        } catch {
            pollError = "Could not mark the CAN capture: \(error.localizedDescription)"
            return false
        }
    }

    /// One row per observed broadcast. Other columns stay empty even if their gauges are still fresh.
    func recordPassiveObservations(_ observations: [(time: TimeInterval, readings: ForesterThermalReadings)],
                                   profile: PassiveCANProfile, wallClockOrigin: Date) {
        guard let writer, let start = passiveRecordingStartUptime else { return }
        for observation in observations where observation.time >= start {
            var values: [String: Double] = [:]
            for channel in profile.channels where recordedIDs.contains(channel.id) {
                values[channel.id] = channel.value(in: observation.readings)
            }
            if !values.isEmpty { writer.append(time: wallClockOrigin.addingTimeInterval(observation.time), values: values) }
        }
        if writer.rowCount != recordedRows { recordedRows = writer.rowCount }
    }

    /// A CSV has a fixed header, so a change in logged parameters starts a new file.
    private func rotateRecordingIfColumnsChanged(_ items: [PollItem]) {
        let wanted = items.filter { loggedIDs.contains($0.parameter.id) }.map { $0.parameter.id + $0.conversion.units }
        let current = writer?.columns.map { $0.id + $0.conversion.units } ?? []
        if wanted != current {
            stopRecording()
            startRecording()
        }
    }

    // MARK: Trouble codes

    func readTroubleCodes() async {
        if mode == .obd { await readOBDTroubleCodes(); return }
        guard let session, connection.isConnected else { return }
        let generation = connectionGeneration
        let defs = codeDefinitions
        guard !defs.isEmpty else {
            codeReadState = .failed("The loaded definitions contain no trouble codes.")
            return
        }
        codeReadState = .reading
        #if os(macOS)
        let snapshotContext = diagnosticWorkspace.context(model: self, source: ssm4Source)
        #endif
        do {
            let report = try await session.run { client in try TroubleCodeReport.read(with: client, definitions: defs) }
            guard generation == connectionGeneration, session === self.session, connection.isConnected else { return }
            currentCodes = report.current
            memorizedCodes = report.memorized
            #if os(macOS)
            let capturedAt = Date()
            let groups = [("Current", report.current), ("Memorized", report.memorized)]
            diagnosticWorkspace.recordEngineCodes(context: snapshotContext, id: "engine-ssm", title: "Engine · Subaru SSM",
                                                  capturedAt: capturedAt, groups: groups)
            #endif
            await readFreezeFrameThroughOpenPort()
            guard generation == connectionGeneration, session === self.session, connection.isConnected else { return }
            #if os(macOS)
            if let frame = freezeFrame {
                diagnosticWorkspace.recordEngineCodes(context: snapshotContext, id: "engine-ssm", title: "Engine · Subaru SSM",
                                                      capturedAt: capturedAt, groups: groups, frame: frame,
                                                      lines: freezeFrameLines, note: frame.summary)
            }
            #endif
            if let identity {
                let status = try? await session.run { client in try EngineDiagnostics.readStatus(with: client, identity: identity) }
                guard generation == connectionGeneration, session === self.session, connection.isConnected else { return }
                engineStatus = status
            }
            codeReadState = .read(Date())
            log("Trouble codes: \(currentCodes.count) current, \(memorizedCodes.count) memorized")
        } catch {
            guard generation == connectionGeneration, session === self.session else { return }
            codeReadState = .failed(error.localizedDescription)
            log("Reading trouble codes failed: \(error.localizedDescription)")
        }
    }

    func clearTroubleCodes() async {
        if mode == .obd { await clearOBDTroubleCodes(); return }
        guard let session, connection.isConnected else { return }
        let generation = connectionGeneration
        clearState = "Clearing…"
        do {
            try await session.run { client in try ClearMemory.perform(with: client) }
            guard generation == connectionGeneration, session === self.session, connection.isConnected else { return }
            clearState = "Memory cleared. Turn the ignition OFF, wait 10 seconds, then turn it back ON."
            log("Clear memory command accepted")
            currentCodes = []
            memorizedCodes = []
            freezeFrame = nil
            freezeFrameError = nil
            codeReadState = .idle
        } catch {
            guard generation == connectionGeneration, session === self.session else { return }
            clearState = "Clearing failed: \(error.localizedDescription)"
        }
    }

    // MARK: Freeze frame

    /// What the engine was doing when the ECU stored a trouble code, from the last read of the codes.
    /// Nil when the ECU has none, and with a cable that cannot ask for it (a KKL cable).
    var freezeFrame: FreezeFrame?
    /// An optional freeze-frame failure does not invalidate a completed trouble-code report.
    var freezeFrameError: String?

    /// The freeze frame's values in the units the app is set to.
    var freezeFrameLines: [FreezeFrame.Line] {
        let system = unitSystem
        let pressure = pressureUnit
        return freezeFrame?.lines(conversion: { AppModel.preferredConversion($0.conversions, system: system, pressure: pressure) },
                                  units: { $0.displayUnits }) ?? []
    }

    /// SSM has no freeze frame of its own, but an OpenPort can ask the ECU for the OBD-II one on CAN.
    /// A car without CAN on its diagnostic plug has nothing to say there, which is no error.
    private func readFreezeFrameThroughOpenPort() async {
        freezeFrame = nil
        freezeFrameError = nil
        guard let session = openPortSession else { return }
        let generation = connectionGeneration
        do {
            let frame = try await session.readFreezeFrame()
            guard generation == connectionGeneration, session === self.session, connection.isConnected else { return }
            freezeFrame = frame
            log(freezeFrame.map { "Freeze frame: stored for \($0.code), \($0.readings.count) values" } ?? "Freeze frame: none stored")
        } catch {
            guard generation == connectionGeneration, session === self.session else { return }
            log("Freeze frame not read: \(error.localizedDescription)")
        }
    }

    /// The ECU refuses some of the chosen values over CAN: say so, instead of gauges that stay empty.
    func ssmValuesRefused(_ ids: [String]) {
        // A report that was on its way while the set of values changed may name one that is no longer asked for.
        let asked = Set(polledItems.map(\.parameter.id))
        let ids = ids.filter(asked.contains)
        guard !ids.isEmpty else { return }
        let names = ids.compactMap { parametersByID[$0]?.name }
        for id in ids { latest[id] = nil }
        obdNotice = "The ECU does not give these values over CAN: \(names.joined(separator: ", ")). The rest keeps coming. To read them, set the Tactrix OpenPort to K-line in Settings."
        log("Refused over CAN: \(names.joined(separator: ", "))")
    }

    // MARK: ECU details

    var vin: String?
    var vinState: String = "–"
    var engineStatus: EngineDiagnostics.Status?

    var fastPoll: Bool = UserDefaults.standard.object(forKey: "fastPoll") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(fastPoll, forKey: "fastPoll")
            session?.fastPoll = fastPoll
            selectionChanged()
        }
    }

    var extendedCount: Int { parameters.filter { $0.kind == .extended }.count }

    var knownECUDescription: String? {
        identity.flatMap { EngineDiagnostics.knownECUs[$0.ecuID] }
    }

    private func readECUDetails() async {
        guard let session, let identity else { return }
        let generation = connectionGeneration
        let status = try? await session.run { client in try EngineDiagnostics.readStatus(with: client, identity: identity) }
        guard generation == connectionGeneration, session === self.session, connection.isConnected else { return }
        engineStatus = status
        if EngineDiagnostics.supportsVIN(identity) {
            do {
                let value = try await session.run { client in try EngineDiagnostics.readVIN(with: client) }
                guard generation == connectionGeneration, session === self.session, connection.isConnected else { return }
                vin = value
                vinState = vin ?? "Not programmed (normal for JDM cars)"
            } catch {
                guard generation == connectionGeneration, session === self.session else { return }
                vinState = "Could not read: \(error.localizedDescription)"
            }
        } else {
            vin = nil
            vinState = "Not supported by this ECU"
        }
    }

    // MARK: Log playback

    var playback: LogPlayback?
    var playbackError: String?
    @ObservationIgnored private var playbackLoadID = UUID()
    #if os(macOS)
    var selectedCANCapture: URL?
    @ObservationIgnored var recordingOpenTask: Task<Void, Never>?
    #endif

    /// The dashboard and trends show the open log instead of live data (only while offline).
    var isPlayingBack: Bool { playback != nil && !connection.isConnected }

    func dashboardTileID(for savedID: String) -> String? {
        parametersByID[savedID] == nil ? equivalentID(for: savedID) : savedID
    }

    var savedVisibleDashboardIDs: [String] {
        var seen: Set<String> = []
        return dashboardIDs.compactMap { id in
            guard let match = dashboardTileID(for: id), seen.insert(match).inserted else { return nil }
            return match
        }
    }

    /// Dashboard gauges to show: the saved ones that exist, or the log's first columns.
    var visibleDashboardIDs: [String] {
        let existing = savedVisibleDashboardIDs
        if isPlayingBack && existing.isEmpty, let playback {
            return Array(playback.parameters.filter { $0.kind != .switchBit }.prefix(9).map(\.id))
        }
        return existing
    }

    /// Loads an independent viewer without modifying the connection, dashboard, or other playheads.
    func makeLogPlayback(_ url: URL) async throws -> LogPlayback? {
        let log = try await Task.detached {
            #if os(macOS)
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            #endif
            return try RecordedLog.load(url)
        }.value
        try Task.checkCancellation()
        guard log.rowCount > 0, !log.columns.isEmpty else { return nil }
        var all = (definitions?.parameterSet(for: nil).parameters ?? []) + [AEMWideband.definition]
        if log.observationRows {
            all = OBDParameters.allParameters + ssm4LoggerReads.values.map(\.loggerParameter) + all
        }
        return LogPlayback(url: url, log: log, definitions: all)
    }

    func openLog(_ url: URL) async {
        guard !Task.isCancelled else { return }
        #if os(macOS)
        diagnosticWorkspace.navigation.showingSnapshots = false
        selectedCANCapture = nil
        #endif
        if playback?.url == url { return }
        closePlayback()
        let loadID = playbackLoadID
        do {
            let loaded = try await makeLogPlayback(url)
            guard loadID == playbackLoadID, !Task.isCancelled else { return }
            guard let playback = loaded else {
                playbackError = "\(url.lastPathComponent) contains no log rows."
                return
            }
            let log = playback.log
            playback.onPlayhead = { [weak self] t in self?.applyPlayback(at: t) }
            self.playback = playback
            lastPlaybackRow = -1
            playbackError = nil
            if !connection.isConnected {
                showPlaybackParameters()
                applyPlayback(at: 0)
            }
            self.log("Opened \(url.lastPathComponent): \(log.rowCount) rows, \(log.columns.count) columns")
        } catch {
            guard loadID == playbackLoadID, !Task.isCancelled else { return }
            playbackError = "Could not open \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    func closePlayback() {
        playbackLoadID = UUID()
        playbackError = nil
        guard let playback else { return }
        playback.pause()
        self.playback = nil
        if !connection.isConnected {
            applyDefinitions()
            resetLive()
        }
    }

    private func showPlaybackParameters() {
        guard let playback else { return }
        parameters = playback.parameters
        parametersByID = Dictionary(playback.parameters.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        extremes = [:]
        for (i, p) in playback.parameters.enumerated() {
            if let r = playback.extremes[i] { extremes[p.id] = r }
        }
    }

    private var lastPlaybackRow = -1

    private func applyPlayback(at t: Double) {
        guard isPlayingBack, let playback else { return }
        let log = playback.log
        let row = playback.playheadRow
        guard row != lastPlaybackRow else { return }
        lastPlaybackRow = row
        latest = playback.values(atRow: row)
        // Trend lines: the minute before the playhead.
        let first = min(row, log.row(at: max(0, t - Self.historySeconds)))
        var history: [String: [ChartPoint]] = [:]
        for (i, p) in playback.parameters.enumerated() {
            var points: [ChartPoint] = []
            points.reserveCapacity(row - first + 1)
            for r in first...row where log.values[i][r].isFinite {
                points.append(ChartPoint(id: r, t: log.time[r], value: log.values[i][r]))
            }
            history[p.id] = points
        }
        self.history = history
        let rate = playback.duration > 0 ? Double(log.rowCount - 1) / playback.duration : 0
        samplesPerSecond = rate
    }

    // MARK: Recipes

    var recipeRun: RecipeRun?
    var logAnalysis: LogAnalysisResult?
    var demoFault: DemoFault = .none {
        didSet { setDemoFault(demoFault) }
    }

    func setDemoFault(_ fault: DemoFault) {
        demoECU?.setFault(fault)
        simulatedELM?.world.setFault(fault)
    }

    func setDemoScenario(_ scenario: DemoScenario?) {
        demoECU?.setScenario(scenario)
        simulatedELM?.world.setScenario(scenario)
    }

    func binding(for recipe: Recipe) -> RecipeBinding {
        var available = parameters
        if let index = available.firstIndex(where: { $0.id == PassiveCANChannel.rpm.id }) {
            // Recipes refer to the standard concept name; the ID still routes this probe to broadcast RPM.
            available[index].name = "Engine Speed"
        }
        return RecipeBinding(recipe: recipe, parameters: available, useWideband: recipesUseWideband)
    }

    func startRecipe(_ recipe: Recipe) {
        guard connection.isConnected else { return }
        let binding = binding(for: recipe)
        guard binding.isRunnable else { return }
        stopRecording()
        let run = RecipeRun(recipe: recipe, binding: binding, context: RecipeContext(identity: identity))
        let url = logsFolder.appendingPathComponent(CSVLogWriter.defaultFileName(prefix: "subiescope_\(recipe.id)"))
        run.writer = try? CSVLogWriter(url: url, columns: binding.pollItems.map {
            CSVLogWriter.Column(id: $0.parameter.id, title: $0.parameter.name, conversion: $0.conversion)
        })
        run.logURL = run.writer == nil ? nil : url
        recipeRun = run
        logAnalysis = nil
        setDemoFault(demoFault)
        setDemoScenario(recipe.steps.first?.demo)
        log("Recipe started: \(recipe.title)")
        startPolling()
    }

    func advanceRecipe(completed: Bool = true) {
        guard let run = recipeRun, run.isRunning else { return }
        run.advance(completed: completed)
        recipeStepChanged(run)
    }

    /// Stop now; with `analyze` the data so far is still analysed.
    func stopRecipe(analyze: Bool) {
        guard let run = recipeRun, run.isRunning else { return }
        if analyze { run.finishEarly() } else { run.abort() }
        finishRecipe(run)
    }

    func dismissRecipe() {
        if let run = recipeRun, run.isRunning { stopRecipe(analyze: false) }
        recipeRun = nil
    }

    func recipeStepChanged(_ run: RecipeRun) {
        if run.isRunning {
            setDemoScenario(run.step?.demo)
        } else {
            finishRecipe(run)
        }
    }

    private func finishRecipe(_ run: RecipeRun) {
        run.writer?.close()
        run.writer = nil
        setDemoScenario(nil)
        if run.findings != nil, let logURL = run.logURL {
            let reportURL = logURL.deletingPathExtension().appendingPathExtension("txt")
            try? run.reportText().write(to: reportURL, atomically: true, encoding: .utf8)
            run.reportURL = reportURL
        }
        log(run.aborted ? "Recipe stopped: \(run.recipe.title)" : "Recipe finished: \(run.recipe.title)")
        startPolling()
    }

    /// Runs a recipe's analysis on an existing CSV log.
    func analyzeLog(_ url: URL, with recipe: Recipe) async {
        do {
            let log = try await Task.detached { try RecordedLog.load(url) }.value
            let (data, available, fromWideband) = RecipeBinding.dataSet(for: recipe, log: log, useWideband: recipesUseWideband)
            let missing = recipe.probes.filter { $0.required && !available.contains($0.key) }
            var analysis = Analysis(log: data, available: available, context: RecipeContext(identity: identity))
            analysis.mixtureFromWideband = fromWideband
            let findings = missing.isEmpty ? recipe.findings(for: analysis) : []
            logAnalysis = LogAnalysisResult(recipe: recipe, logName: url.lastPathComponent, findings: findings, missing: missing)
        } catch {
            logAnalysis = LogAnalysisResult(recipe: recipe, logName: url.lastPathComponent,
                                            findings: [Finding(.fail, "Could not read the log", error.localizedDescription)], missing: [])
        }
    }

    // MARK: Console

    func log(_ text: String) {
        appendConsole(ConsoleLine(id: nextConsoleID(), time: Date(), kind: nil, text: text))
        DiagnosticLog.shared.info("app", text)
    }

    func logTraffic(_ direction: SSMTrafficDirection, _ bytes: [UInt8]) {
        if trafficLogBudget > 0 {
            trafficLogBudget -= 1
            DiagnosticLog.shared.debug("ssm", "\(direction) \(bytes.hexString)")
        }
        guard consoleCapturesTraffic else { return }
        appendConsole(ConsoleLine(id: nextConsoleID(), time: Date(), kind: direction, text: bytes.hexString))
    }

    /// A line of the conversation with a Tactrix OpenPort: its commands, replies and message frames.
    func logOpenPort(_ line: String) {
        if trafficLogBudget > 0 {
            trafficLogBudget -= 1
            DiagnosticLog.shared.debug("openport", line)
        }
        guard consoleCapturesTraffic else { return }
        appendConsole(ConsoleLine(id: nextConsoleID(), time: Date(), kind: nil, text: line))
    }

    func nextConsoleID() -> Int {
        consoleCounter += 1
        return consoleCounter
    }

    func appendConsole(_ line: ConsoleLine) {
        consoleLines.append(line)
        if consoleLines.count > 3000 { consoleLines.removeFirst(consoleLines.count - 3000) }
    }

    func clearConsole() { consoleLines = [] }
}
