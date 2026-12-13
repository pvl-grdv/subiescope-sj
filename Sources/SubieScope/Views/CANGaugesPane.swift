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

    private func filtered(_ gauges: [CANRecordedGauge]) -> [CANRecordedGauge] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return gauges }
        return gauges.filter { gauge in
            let series = gauge.series
            return [gauge.title, series.signal.name, series.messageName, series.interface, canFrameID(series.messageID)]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var body: some View {
        let gauges = series.flatMap(CANRecordedGauge.options(for:))
        HSplitView {
            VStack(spacing: 0) {
                TextField("Search CAN signals", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .padding(10)
                List(filtered(gauges)) { gauge in
                    Toggle(isOn: Binding(
                        get: { model.selectedGaugeIDs.contains(gauge.id) },
                        set: { selected in
                            if selected { model.selectedGaugeIDs.insert(gauge.id) }
                            else { model.selectedGaugeIDs.remove(gauge.id) }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(gauge.title).lineLimit(1)
                            Text(gauge.series.sourceLabel).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
            .frame(minWidth: 230, idealWidth: 270, maxWidth: 350)

            if model.selectedGaugeIDs.isEmpty {
                ContentUnavailableView("Choose signals", systemImage: "gauge.with.dots.needle.33percent",
                                       description: Text("Select recorded signals to show as gauges."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 165), spacing: 12)], spacing: 12) {
                        ForEach(gauges.filter { model.selectedGaugeIDs.contains($0.id) }) { gauge in
                            CANCaptureGauge(gauge: gauge, time: model.playhead)
                        }
                    }
                    .padding(12)
                }
            }
        }
    }
}

private struct CANCaptureGauge: View {
    let gauge: CANRecordedGauge
    let time: Double

    private var series: CANSignalSeries { gauge.series }

    private var maximumAge: Double {
        ForesterCANDashboard.maximumAge(for: series.messageID, isExtended: series.isExtended)
    }

    private func gaugeRange(using conversion: Conversion?) -> ClosedRange<Double>? {
        let signal = series.signal
        guard (gauge.usesRawCVTCode || signal.valueDescriptions.isEmpty),
              signal.trueWhenRawEquals == nil, signal.bitLength > 1,
              let lower = conversion?.gaugeMin ?? signal.minimum,
              let upper = conversion?.gaugeMax ?? signal.maximum, lower < upper else { return nil }
        return lower...upper
    }

    var body: some View {
        let snapshot = series.snapshot(at: time)
        let value = snapshot?.gaugeValue(maximumAge: maximumAge)
        let conversion = gauge.conversion
        let range = gaugeRange(using: conversion)
        GroupBox {
            VStack(spacing: 6) {
                Text(gauge.title).font(.headline)
                Text(series.sourceLabel).font(.caption).foregroundStyle(.secondary)
                if let range {
                    ArcGauge(value: value, range: range, peak: nil, tint: .accentColor, showsNeedle: true)
                        .frame(height: 88)
                        .accessibilityHidden(true)
                }
                Text(value.map { reading in
                    gauge.readout(reading, enumLabel: snapshot?.observation.enumLabel) ?? canValue(reading)
                } ?? "—")
                    .font(.title2.monospacedDigit())
                if gauge.channel != .selectorPosition, let unit = conversion?.units ?? series.signal.unit {
                    Text(unit).font(.caption).foregroundStyle(.secondary)
                } else if range != nil {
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
    var sourceLabel: String { "\(interface) · \(canFrameID(messageID)) · \(isExtended ? "29-bit" : "11-bit")" }
}
