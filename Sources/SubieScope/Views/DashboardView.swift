import SSMKit
import SwiftUI

struct DashboardView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingPicker = false
    @State private var dragging: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if model.definitions == nil && model.mode == .ssm {
                    DefinitionsBanner()
                }
                if model.isPlayingBack, let playback = model.playback {
                    DashboardPlaybackBar(playback: playback)
                } else if !model.connection.isConnected && model.connection != .connecting {
                    OfflineBanner()
                }
                if let error = model.pollError, model.connection.isConnected {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.callout)
                }
                if model.diagnosticPollingPaused, model.connection.isConnected {
                    Button(Locale.current.language.languageCode?.identifier == "ru"
                           ? "Возобновить опрос ЭБУ" : "Resume diagnostic polling") {
                        model.resumeDiagnosticPolling()
                    }
                }
                if let notice = model.obdNotice, model.connection.isConnected {
                    Label(notice, systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }
                if model.mode == .obd, model.connection.isConnected {
                    let hidden = model.dashboardIDs.count - model.visibleDashboardIDs.count
                    if hidden > 0 {
                        Label("\(hidden) gauge\(hidden == 1 ? " is" : "s are") unavailable in this session. Add others with the + tile.",
                              systemImage: "eye.slash")
                            .foregroundStyle(.secondary)
                            .font(.callout)
                    }
                }
                DashboardGridLayout {
                    ForEach(model.visibleDashboardIDs, id: \.self) { id in
                        if let parameter = model.parametersByID[id] {
                            let config = model.tileConfig(for: id)
                            GaugeTile(parameter: parameter, config: config)
                                .tileSpan(config.size)
                                .opacity(dragging == id ? 0.4 : 1)
                                .draggable(id) {
                                    Text(parameter.displayName)
                                        .padding(10)
                                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                                        .onAppear { dragging = id }
                                }
                                .dropDestination(for: String.self) { items, _ in
                                    dragging = nil
                                    guard let moved = items.first else { return false }
                                    model.moveTile(moved, before: id)
                                    return true
                                } isTargeted: { _ in }
                                .contextMenu { GaugeTileMenu(parameter: parameter, config: config) }
                        }
                    }
                    addButton.tileSpan(.small)
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: model.visibleDashboardIDs)
                Text("Use a gauge’s menu to change its style, size, or position. You can also right-click or drag gauges.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                if model.activePassiveProfile != nil {
                    if model.visibleDashboardIDs.contains(PassiveCANChannel.cvtf.id) {
                        Text("The TCM can also report 80 °C (176 °F) when the CVT fluid temperature sensor fails.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    RecordingBar()
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            .padding(18)
        }
        .onDrop(of: [.text], isTargeted: nil) { _ in dragging = nil; return false }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    model.resetExtremes()
                } label: {
                    Label("Reset Peaks", systemImage: "arrow.counterclockwise.circle")
                }
                .help("Reset the min/max markers")
            }
        }
        .sheet(isPresented: $showingPicker) {
            ParameterPicker(title: "Add Gauge", exclude: Set(model.visibleDashboardIDs)) { parameter in
                model.dashboardIDs.append(parameter.id)
            }
        }
    }

    private var addButton: some View {
        Button {
            showingPicker = true
        } label: {
            VStack(spacing: 8) {
                Image(systemName: "plus.circle").font(.system(size: 28, weight: .light))
                Text("Add Gauge").font(.callout)
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 14).strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])).foregroundStyle(.quaternary))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Shared by the visible menu and the context menu, including alternatives to dragging.
struct GaugeTileMenu: View {
    @Environment(AppModel.self) private var model
    let parameter: ParameterDefinition
    let config: TileConfig

    private var id: String { parameter.id }
    private var visibleIndex: Int? { model.visibleDashboardIDs.firstIndex(of: id) }

    var body: some View {
        if model.selectedForesterProfile != nil && !model.isPlayingBack {
            Text(model.readingSourceLabel(parameter))
            Divider()
        }
        if parameter.kind != .switchBit && !parameter.isForesterSelectorCode {
            Picker("Style", selection: Binding(get: { config.style }, set: { model.setTileStyle(id, $0) })) {
                ForEach(GaugeStyle.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
            }
        }
        Picker("Size", selection: Binding(get: { config.size }, set: { model.setTileSize(id, $0) })) {
            ForEach(TileSize.allCases) { Text($0.label).tag($0) }
        }
        if parameter.conversions.count > 1 {
            Menu("Units") {
                ForEach(parameter.conversions, id: \.units) { c in
                    Button(c.displayUnits) { model.unitChoice[parameter.id] = c.units }
                }
            }
        }
        if parameter.kind != .switchBit && !parameter.isForesterSelectorCode {
            Button("Reset Min/Max") { model.resetExtremes(for: id) }
        }
        Divider()
        Button("Move Earlier") { move(by: -1) }
            .disabled(!canMove(by: -1))
        Button("Move Later") { move(by: 1) }
            .disabled(!canMove(by: 1))
        Button("Move to Start") { model.moveTile(id, before: model.dashboardIDs.first ?? id) }
            .disabled(storedIndex(for: id) == nil || visibleIndex == nil || visibleIndex == 0)
        Button("Remove from Dashboard", role: .destructive) {
            model.dashboardIDs.removeAll { $0 == id || model.equivalentID(for: $0) == id }
        }
        .disabled(storedIndex(for: id) == nil)
    }

    private func move(by offset: Int) {
        let visible = model.visibleDashboardIDs
        guard let index = visible.firstIndex(of: id), visible.indices.contains(index + offset),
              let source = storedIndex(for: id),
              let destination = storedIndex(for: visible[index + offset]) else { return }
        model.dashboardIDs.swapAt(source, destination)
    }

    private func canMove(by offset: Int) -> Bool {
        let visible = model.visibleDashboardIDs
        guard let index = visible.firstIndex(of: id), visible.indices.contains(index + offset) else { return false }
        return storedIndex(for: id) != nil && storedIndex(for: visible[index + offset]) != nil
    }

    private func storedIndex(for visibleID: String) -> Int? {
        // The ECU may expose an equivalent 1/2/4-byte parameter instead of the saved ID.
        model.dashboardIDs.firstIndex(of: visibleID)
            ?? model.dashboardIDs.firstIndex { model.equivalentID(for: $0) == visibleID }
    }
}

struct OfflineBanner: View {
    @Environment(AppModel.self) private var model
    @State private var showingCANCapture = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: model.mode.symbol)
                .font(.title2)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text("Not connected").font(.headline)
                Text(model.mode == .obd
                     ? "Plug the adapter into the OBD port under the dashboard, turn the ignition ON (engine running or not), pick the adapter in the sidebar, then press Connect. No adapter handy? Pick \"Demo OBD-II car\" in the adapter menu."
                     : "Plug the cable into the OBD port under the dashboard, turn the ignition ON (engine running or not), then press Connect. No cable handy? Pick \"Demo ECU\" in the cable menu.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open CAN Recording…", systemImage: "waveform.path") { showingCANCapture = true }
                    .buttonStyle(.borderless)
            }
            Spacer()
            if model.mode == .ssm {
                Button("Cable Setup…") { model.showCableSetup = true }
            } else {
                Button("Connection Type…") { model.showModeChooser = true }
            }
            Button("Connect") { Task { await model.connect() } }
                .buttonStyle(.borderedProminent)
                .disabled(model.connection == .connecting)
        }
        .padding(14)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
        .sheet(isPresented: $showingCANCapture) { CANCaptureView() }
    }
}

struct SwitchPill: View {
    let isOn: Bool
    let known: Bool

    var body: some View {
        Text(known ? (isOn ? "ON" : "OFF") : "–")
            .font(.system(size: 22, weight: .bold, design: .rounded))
            .padding(.horizontal, 22)
            .padding(.vertical, 8)
            .background(isOn ? Color.green.opacity(0.25) : Color.secondary.opacity(0.15), in: Capsule())
            .foregroundStyle(isOn ? .green : .secondary)
    }
}

/// 240° arc gauge with min/max markers.
struct ArcGauge: View {
    let value: Double?
    let range: ClosedRange<Double>
    let peak: ClosedRange<Double>?
    let tint: Color
    var showsNeedle = false

    private let start = Angle.degrees(150)
    private let sweep = 240.0

    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height * 1.25)
            let lineWidth = size * 0.055
            ZStack {
                ArcShape(start: start, degrees: sweep)
                    .stroke(.quaternary, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                let origin = range.lowerBound < 0 && range.upperBound > 0 ? fraction(0) : 0
                let end = fraction(value)
                if let value, value.isFinite {
                    ArcShape(start: start + .degrees(sweep * min(origin, end)), degrees: sweep * abs(end - origin))
                        .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                }
                if origin > 0 {
                    Marker(start: start, degrees: sweep * origin, length: lineWidth * 1.2)
                        .stroke(.secondary.opacity(0.6), lineWidth: 1)
                }
                if showsNeedle, let value, value.isFinite {
                    let angle = start.radians + Angle.degrees(sweep * end).radians
                    Path { path in
                        let center = CGPoint(x: size / 2, y: size / 2)
                        let radius = size * 0.40
                        path.move(to: center)
                        path.addLine(to: CGPoint(x: center.x + radius * cos(angle),
                                                 y: center.y + radius * sin(angle)))
                    }
                    .stroke(.primary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    Circle().fill(.primary).frame(width: 5, height: 5)
                }
                if let peak {
                    Marker(start: start, degrees: sweep * fraction(peak.upperBound), length: lineWidth * 1.6)
                        .stroke(.primary.opacity(0.55), lineWidth: 2)
                    Marker(start: start, degrees: sweep * fraction(peak.lowerBound), length: lineWidth * 1.6)
                        .stroke(.primary.opacity(0.25), lineWidth: 2)
                }
            }
            .frame(width: size, height: size)
            .position(x: geo.size.width / 2, y: size / 2 + lineWidth)
        }
    }

    private func fraction(_ v: Double?) -> Double {
        guard let v, v.isFinite, range.upperBound > range.lowerBound else { return 0 }
        return min(1, max(0, (v - range.lowerBound) / (range.upperBound - range.lowerBound)))
    }
}

struct ArcShape: Shape {
    var start: Angle
    var degrees: Double

    var animatableData: Double {
        get { degrees }
        set { degrees = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: rect.width / 2 * 0.88,
                 startAngle: start, endAngle: start + .degrees(degrees), clockwise: false)
        return p
    }
}

struct Marker: Shape {
    var start: Angle
    var degrees: Double
    var length: CGFloat

    func path(in rect: CGRect) -> Path {
        let r = rect.width / 2 * 0.88
        let a = (start + .degrees(degrees)).radians
        // Resolve the Double trigonometric overload before mixing with CoreGraphics coordinates.
        let cosine: Double = cos(a)
        let sine: Double = sin(a)
        let dx = CGFloat(cosine)
        let dy = CGFloat(sine)
        let c = CGPoint(x: rect.midX, y: rect.midY)
        var p = Path()
        p.move(to: CGPoint(x: c.x + dx * (r - length / 2), y: c.y + dy * (r - length / 2)))
        p.addLine(to: CGPoint(x: c.x + dx * (r + length / 2), y: c.y + dy * (r + length / 2)))
        return p
    }
}

/// Searchable list for choosing one parameter.
struct ParameterPicker: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let title: String
    let exclude: Set<String>
    let onPick: (ParameterDefinition) -> Void
    @State private var query = ""
    @FocusState private var searchIsFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding()
            TextField("Search parameters", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchIsFocused)
                .padding(.horizontal)
            List(filtered) { p in
                Button {
                    onPick(p)
                    dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(p.name)
                            Text(model.readingSourceLabel(p)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "plus.circle").foregroundStyle(Color.scopeBlue)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(width: 440, height: 520)
        .defaultFocus($searchIsFocused, true)
    }

    private var filtered: [ParameterDefinition] {
        model.parameters.filter { !exclude.contains($0.id) }
            .filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
    }
}

extension AppModel {
    func readingSourceLabel(_ parameter: ParameterDefinition) -> String {
        if isPlayingBack && playback?.isObservationRecording == true {
            return PassiveCANChannel.allCases.contains { $0.id == parameter.id } ? "CAN broadcast" : "Recorded parameter"
        }
        guard mode == .obd, selectedAdapterID == Self.nativeOpenPortID, !isPlayingBack else {
            return parameter.kind.label
        }
        if broadcastChannel(for: parameter.id) != nil { return "CAN broadcast" }
        if ssm4LoggerReads[parameter.id] != nil { return "SSM4 diagnostic request" }
        if parameter.kind == .external { return parameter.kind.label }
        if parameter.kind == .calculated { return "Calculated from OBD-II requests" }
        return "OBD-II diagnostic request"
    }
}

extension ParameterKind {
    var label: String {
        switch self {
        case .standard: return "Standard"
        case .extended: return "Extended (ECU specific)"
        case .switchBit: return "Switch"
        case .calculated: return "Calculated"
        case .external: return "Wideband gauge"
        }
    }
}

/// Transport shown above the gauges while a log plays back.
struct DashboardPlaybackBar: View {
    @Environment(AppModel.self) private var model
    let playback: LogPlayback

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "play.rectangle").font(.title3).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text("Playing back \(playback.url.lastPathComponent)").font(.callout.weight(.medium)).lineLimit(1)
                Text("Gauges show the log, min/max are for the whole log.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { playback.togglePlay() } label: {
                Label(playback.isPlaying ? "Pause Playback" : "Play Log", systemImage: playback.isPlaying ? "pause.fill" : "play.fill")
                    .labelStyle(.iconOnly)
                    .frame(width: 16)
            }
            .buttonStyle(.borderedProminent)
            Slider(value: Binding(get: { playback.playhead }, set: { playback.seek($0) }), in: 0...max(playback.duration, 0.001))
                .frame(minWidth: 180, maxWidth: 320)
                .accessibilityLabel("Playback position")
                .accessibilityValue("\(formatLogTime(playback.playhead)) of \(formatLogTime(playback.duration))")
            Text("\(formatLogTime(playback.playhead)) / \(formatLogTime(playback.duration))")
                .font(.callout.monospacedDigit())
            Menu("\(playback.speed.formatted())×") {
                ForEach(LogPlayback.speeds, id: \.self) { s in Button("\(s.formatted())×") { playback.speed = s } }
            }
            .fixedSize()
            .accessibilityLabel("Playback speed")
            .accessibilityValue("\(playback.speed.formatted()) times")
            Button("Charts") { model.section = .logs }
            Button {
                model.closePlayback()
                Task { await model.connect() }
            } label: {
                Label("Connect to Car", systemImage: "bolt.horizontal.fill")
            }
            .help("Stop the playback and show live data from the car")
            Button { model.closePlayback() } label: {
                Label("Close Log", systemImage: "xmark").labelStyle(.iconOnly)
            }
                .buttonStyle(.borderless)
                .help("Close the log")
        }
        .padding(12)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }
}

/// Shown until RomRaider's parameter definitions are available.
struct DefinitionsBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 12) {
            if model.downloadingDefinitions {
                ProgressView().controlSize(.small)
                Text("Downloading the parameter definitions (one time only)…")
            } else {
                Image(systemName: "icloud.and.arrow.down").foregroundStyle(.orange)
                Text(model.definitionsError ?? "The parameter definitions are missing.")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Try Again") { Task { await model.downloadDefinitions() } }
            }
        }
        .font(.callout)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
    }
}
