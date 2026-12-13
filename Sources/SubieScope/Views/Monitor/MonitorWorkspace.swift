import Foundation
import Observation
import SSMKit

@MainActor @Observable
final class MonitorWorkspace {
    enum Mode { case live, trips }
    var mode = Mode.trips
    var query = ""
    var selectedOnly = false
    var selectedLive: [MonitorChannel] = []
    var selectedTrips: [MonitorChannel] = []
    var selected: [MonitorChannel] {
        get { mode == .live ? selectedLive : selectedTrips }
        set { if mode == .live { selectedLive = newValue } else { selectedTrips = newValue } }
    }

    private(set) var primary: MonitorRecording?
    private(set) var secondary: MonitorRecording?
    private(set) var urlA: URL?
    private(set) var urlB: URL?
    // Only remember successful opens. The logs folder may require permission or be offline.
    private(set) var recent: [URL] = []
    private(set) var isLoading = false
    private(set) var revision = UUID()
    var error: String?
    var focus = 0.0
    var zoom = 1
    var marker: Double?
    @ObservationIgnored private var loading: Task<Void, Never>?
    private let presetsKey = "DataMonitor.channelSets.v1"
    private(set) var presets = MonitorPresets()

    init() {
        if let data = UserDefaults.standard.data(forKey: presetsKey) {
            do { presets = try JSONDecoder().decode(MonitorPresets.self, from: data) }
            catch { self.error = "Could not read saved channel sets. \(error.localizedDescription)" }
        }
    }

    func save(_ name: String, replacing id: UUID?) throws {
        var updated = presets
        try updated.save(name: name, channels: selected, replacing: id)
        try persist(updated)
    }

    func remove(_ id: UUID) {
        var updated = presets
        updated.remove(id: id)
        do { try persist(updated) } catch { self.error = error.localizedDescription }
    }

    private func persist(_ updated: MonitorPresets) throws {
        let data = try JSONEncoder().encode(updated)
        UserDefaults.standard.set(data, forKey: presetsKey)
        presets = updated
    }

    var duration: Double { max(primary?.duration ?? 0, secondary?.duration ?? 0) }
    var visible: ClosedRange<Double> {
        let total = max(duration, 0.001)
        let span = total / Double(zoom)
        let lower = min(max(0, focus - span / 2), total - span)
        return lower...(lower + span)
    }

    func select(_ channel: MonitorChannel, enabled: Bool) {
        selected.removeAll { $0.id == channel.id }
        if enabled { selected.append(channel) }
    }

    func cancel() {
        loading?.cancel()
        loading = nil
        isLoading = false
    }

    func clearComparison() {
        cancel()
        secondary = nil
        urlB = nil
        focus = min(duration, focus)
        marker = nil
        revision = UUID()
    }

    func clear() {
        clearComparison()
        primary = nil
        urlA = nil
        focus = 0
        zoom = 1
        selectedTrips.removeAll()
        query = ""
        selectedOnly = false
    }

    func open(_ url: URL, compare: Bool, source: SSM4ReferenceSource.Selection?) {
        mode = .trips
        cancel()
        guard ["csv", "log", "can", "candump", "txt", "ssif"].contains(url.pathExtension.lowercased()) else {
            error = "Choose a CSV, SSM4 .SSIF or candump recording."
            return
        }
        let asB = compare && primary != nil
        isLoading = true
        loading = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                try CANCaptureSource.withAccess(to: url) {
                    let isCAN = RecordingFormat(url: url) == .can
                    let file = try CANCaptureSource(url: url)
                    let journal = try CANSessionSummary.companionJournal(for: url).map { try CANCaptureSource(url: $0) }
                    let sets = journal == nil ? [] : (source?.catalog.foresterSJReadSets ?? [])
                    let trip = try MonitorRecording.load(url, isCAN: isCAN, readSets: sets)
                    try file.checkUnchanged()
                    try journal?.checkUnchanged()
                    return trip
                }
            }
            do {
                let recording = try await withTaskCancellationHandler { try await worker.value }
                    onCancel: { worker.cancel() }
                guard let self, !Task.isCancelled else { return }
                self.recent = [url] + self.recent.filter { $0 != url }.prefix(3)
                if asB {
                    self.secondary = recording
                    self.urlB = url
                } else {
                    self.primary = recording
                    self.urlA = url
                    if self.selectedTrips.isEmpty {
                        let preferred = ["Engine_RPM", "CVTF_Temp", "Coolant_Temp", "Measured Engine RPM",
                                         "CVT Fluid Temperature", "Coolant Temperature"]
                        let available = recording.channels.filter { !$0.points.isEmpty }
                        let matches = preferred.compactMap { name in available.first { $0.channel.name == name } }
                        self.selectedTrips = (matches.isEmpty ? available : matches).prefix(3).map(\.channel)
                    }
                }
                self.revision = UUID()
                self.isLoading = false
                self.query = ""
                self.selectedOnly = false
                self.focus = 0
                self.zoom = 1
                self.marker = nil
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.isLoading = false
                self.error = error.localizedDescription
            }
        }
    }
}

@MainActor
extension AppModel {
    func openMonitor(_ url: URL, compare: Bool = false) {
        section = .monitor
        monitor.open(url, compare: compare, source: ssm4Source.selection)
    }

    /// Selections are observers only. Polling remains exclusively under Logger / Dashboard control.
    var monitorParameters: [(channel: MonitorChannel, parameter: String)] {
        parameters.compactMap { parameter in
            guard let conversion = conversion(for: parameter) else { return nil }
            let id = parameter.id
            let group: String
            if let read = ssm4LoggerReads[id] {
                group = String(format: "SSM4 · 0x%03X", read.endpoint.requestID)
            } else {
                group = readingSourceLabel(parameter)
            }
            let key: String
            if let read = ssm4LoggerReads[id], read.definition.signals.count == 1,
               let signal = read.definition.signals.first, signal.enumeration.isEmpty,
               read.definition.applicability.ecuIdentifiers.count == 1,
               let family = read.definition.applicability.ecuIdentifiers.first {
                key = MonitorChannel.factoryKey(family: family, number: signal.id, name: parameter.name, unit: conversion.units)
            } else {
                key = MonitorChannel.key("parameter", id, conversion.units)
            }
            return (MonitorChannel(id: key, name: parameter.name, unit: conversion.units, group: group), id)
        }
    }
}
