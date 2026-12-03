import SSMKit
import SwiftUI

struct CANCapturePlaybackBar: View {
    @Bindable var model: CANCaptureModel
    let duration: Double

    var body: some View {
        HStack {
            Button {
                model.togglePlayback()
            } label: {
                Label(model.isPlaying ? "Pause" : "Play", systemImage: model.isPlaying ? "pause.fill" : "play.fill")
            }
            .disabled(duration <= 0)
            Slider(value: $model.playhead, in: 0...(duration > 0 ? duration : 1)) {
                Text("Capture time")
            }
            .disabled(duration <= 0)
            .accessibilityValue(canTime(model.playhead))
            Text("\(canTime(model.playhead)) / \(canTime(duration))")
                .font(.callout.monospacedDigit())
            Menu("\(model.playbackSpeed.formatted())×") {
                ForEach(LogPlayback.speeds, id: \.self) { speed in
                    Button("\(speed.formatted())×") { model.playbackSpeed = speed }
                }
            }
            .fixedSize()
            .disabled(duration <= 0)
            .accessibilityLabel("Playback speed")
            .accessibilityValue("\(model.playbackSpeed.formatted()) times")
        }
    }
}

struct CANGaugesPane: View {
    @Bindable var model: CANCaptureModel
    let series: [CANSignalSeries]
    @State private var search = ""

    private var filtered: [CANSignalSeries] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return series }
        return series.filter {
            [$0.gaugeTitle, $0.signal.name, $0.messageName, $0.interface, canFrameID($0.messageID)]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                TextField("Search CAN signals", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .padding(10)
                List(filtered) { signal in
                    Toggle(isOn: Binding(
                        get: { model.gaugeSeriesIDs.contains(signal.id) },
                        set: { selected in
                            if selected { model.gaugeSeriesIDs.insert(signal.id) }
                            else { model.gaugeSeriesIDs.remove(signal.id) }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(signal.gaugeTitle).lineLimit(1)
                            Text(signal.sourceLabel).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
            .frame(minWidth: 230, idealWidth: 270, maxWidth: 350)

            if model.gaugeSeriesIDs.isEmpty {
                ContentUnavailableView("Choose signals", systemImage: "gauge.with.dots.needle.33percent",
                                       description: Text("Select recorded signals to show as gauges."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 165), spacing: 12)], spacing: 12) {
                        ForEach(series.filter { model.gaugeSeriesIDs.contains($0.id) }) { signal in
                            CANCaptureGauge(series: signal, time: model.playhead)
                        }
                    }
                    .padding(12)
                }
            }
        }
    }
}

private struct CANCaptureGauge: View {
    let series: CANSignalSeries
    let time: Double

    private var maximumAge: Double {
        ForesterCANDashboard.maximumAge(for: series.messageID, isExtended: series.isExtended)
    }

    private func gaugeRange(using conversion: Conversion?) -> ClosedRange<Double>? {
        let signal = series.signal
        guard signal.valueDescriptions.isEmpty, signal.trueWhenRawEquals == nil, signal.bitLength > 1,
              let lower = conversion?.gaugeMin ?? signal.minimum,
              let upper = conversion?.gaugeMax ?? signal.maximum, lower < upper else { return nil }
        return lower...upper
    }

    var body: some View {
        let snapshot = series.snapshot(at: time)
        let value = snapshot?.gaugeValue(maximumAge: maximumAge)
        let channel = PassiveCANChannel.recordedChannel(for: series)
        let parameter = channel?.parameter
        let conversion = parameter?.conversions.first
        GroupBox {
            VStack(spacing: 6) {
                Text(series.gaugeTitle).font(.headline)
                Text(series.sourceLabel).font(.caption).foregroundStyle(.secondary)
                if let range = gaugeRange(using: conversion) {
                    ArcGauge(value: value, range: range, peak: nil, tint: .accentColor, showsNeedle: true)
                        .frame(height: 88)
                        .accessibilityHidden(true)
                }
                Text(value.map { reading in
                    snapshot?.observation.enumLabel ?? parameter?.foresterDiscreteReadout(reading)
                        ?? conversion?.formatted(reading) ?? canValue(reading)
                } ?? "—")
                    .font(.title2.monospacedDigit())
                if channel != .selectorPosition, let unit = conversion?.units ?? series.signal.unit {
                    Text(unit).font(.caption).foregroundStyle(.secondary)
                } else if gaugeRange(using: conversion) != nil {
                    Text("Unit unspecified").font(.caption).foregroundStyle(.secondary)
                }
                if value == nil {
                    Text(unavailableLabel(snapshot)).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .accessibilityElement(children: .combine)
    }

    private func unavailableLabel(_ snapshot: CANSignalSnapshot?) -> String {
        guard let snapshot else { return "No reading yet" }
        if snapshot.age > maximumAge { return "Stale reading" }
        if snapshot.observation.isOutsideDeclaredRange { return "Outside declared range" }
        return "Reading unavailable"
    }
}

private extension CANSignalSeries {
    var gaugeTitle: String { PassiveCANChannel.recordedChannel(for: self)?.title ?? signal.name }
    var sourceLabel: String { "\(interface) · \(canFrameID(messageID)) · \(isExtended ? "29-bit" : "11-bit")" }
}
