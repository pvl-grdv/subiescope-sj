import SSMKit
import SwiftUI

struct MonitorPlot: View {
    let channel: MonitorChannel
    let first: MonitorSeries?
    let second: MonitorSeries?
    let comparing: Bool
    let range: ClosedRange<Double>
    let cursor: Double
    let marker: Double?
    let end: Double
    @Binding var hover: Double?
    let seek: ((Double) -> Void)?
    let remove: () -> Void

    private var span: Double { max(0.000_001, range.upperBound - range.lowerBound) }
    private var limits: ClosedRange<Double> {
        let minY = [first?.stats.minimum, second?.stats.minimum].compactMap { $0 }.min() ?? 0
        let maxY = [first?.stats.maximum, second?.stats.maximum].compactMap { $0 }.max() ?? 0
        let pad = max(0.001, maxY == minY ? 1 : (maxY - minY) * 0.09)
        return (minY - pad)...(maxY + pad)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(channel.name).font(.headline).lineLimit(1).help(channel.name)
                    Text(channel.group).foregroundStyle(.secondary).font(.caption)
                }
                Spacer(minLength: 4)
                reading(first, label: comparing ? "A" : "", color: .blue)
                if comparing { reading(second, label: "B", color: .orange) }
                Button(action: remove) { Image(systemName: "xmark") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Remove \(channel.name)")
            }
            if first == nil && second == nil {
                Text("Unavailable in this source").foregroundStyle(.secondary).padding(.vertical, 12)
            } else {
                plot
                HStack {
                    Text(monitorTime(range.lowerBound))
                    Spacer()
                    Text(monitorTime(range.upperBound))
                }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                summary(first, label: comparing ? "A" : "")
                if comparing { summary(second, label: "B") }
            }
        }.padding(.horizontal, 16).padding(.vertical, 11)
    }

    @ViewBuilder
    private func reading(_ series: MonitorSeries?, label: String, color: Color) -> some View {
        let tolerance = min(0.25, max(span / 300, (series?.stats.medianInterval ?? 0) * 0.6))
        let sample = series?.nearest(to: cursor, within: tolerance)
        VStack(alignment: .trailing, spacing: 1) {
            HStack(spacing: 4) {
                if !label.isEmpty { Text(label).font(.caption.bold()) }
                if let sample {
                    Text(formatted(sample.value, series)).fontWeight(.semibold)
                    if !channel.unit.isEmpty { Text(channel.unit).font(.caption) }
                } else { Text("—") }
            }.foregroundStyle(color)
            Text(sample.map { monitorTime($0.time) } ?? (series == nil ? "Unavailable" : "No sample"))
                .font(.caption2).foregroundStyle(.secondary)
        }.monospacedDigit().fixedSize()
    }

    private func formatted(_ value: Double, _ series: MonitorSeries?) -> String {
        if let n = Int(exactly: value), let label = series?.labels[n] { return label }
        return monitorNumber(value)
    }

    @ViewBuilder
    private func summary(_ series: MonitorSeries?, label: String) -> some View {
        if let series {
            let stats = series.stats
            let rate = stats.hertz.map { "\(monitorNumber($0)) Hz" } ?? "— Hz"
            let interval = stats.maxInterval.map { "Max Δt \(monitorTime($0))" } ?? (stats.samples == 0 ? "No readings" : "Single timestamp")
            let prefix = label.isEmpty ? "" : label + "   "
            Text("\(prefix)\(stats.samples) samples · \(rate) · \(interval) · \(stats.gaps) gaps · \(stats.missing) unavailable")
                .foregroundStyle(.secondary).font(.caption.monospacedDigit())
                .help("Rate uses the first and last sample. Gaps mark missing data or a long interval. Transport errors require a journal.")
            if let marker {
                let selected = min(marker, end)...max(marker, end)
                let tolerance = min(0.25, max(span / 300, (stats.medianInterval ?? 0) * 0.6))
                let a = series.nearest(to: marker, within: tolerance).map { formatted($0.value, series) } ?? "—"
                let b = series.nearest(to: end, within: tolerance).map { formatted($0.value, series) } ?? "—"
                Text("\(prefix)Start \(a)   →   End \(b) \(channel.unit)").font(.caption.monospacedDigit())
                if let result = series.interval(selected) {
                    Text("\(prefix)\(result.count) in range · Min \(monitorNumber(result.minimum)) · Mean \(monitorNumber(result.average)) · Max \(monitorNumber(result.maximum))")
                        .font(.caption.monospacedDigit())
                } else if !series.labels.isEmpty {
                    Text("\(prefix)State channel · No numeric mean").font(.caption)
                } else {
                    Text("\(prefix)No samples in range").font(.caption)
                }
            }
        }
    }

    private var plot: some View {
        let yRange = limits
        return HStack(spacing: 6) {
            VStack(alignment: .trailing) {
                Text(monitorNumber(yRange.upperBound))
                Spacer()
                Text(monitorNumber(yRange.lowerBound))
            }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary).frame(width: 54, alignment: .trailing)
            GeometryReader { proxy in
                ZStack {
                    MonitorLines(first: first, second: second, range: range, limits: yRange)
                    if let marker {
                        let left = x(min(marker, end), proxy.size.width)
                        let right = x(max(marker, end), proxy.size.width)
                        Rectangle().fill(.teal.opacity(0.12)).frame(width: max(0, right - left))
                            .position(x: (left + right) / 2, y: proxy.size.height / 2)
                        rule(marker, color: .teal, size: proxy.size)
                    }
                    rule(cursor, color: .secondary, size: proxy.size)
                }
                .clipped().contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let point): hover = time(point.x, proxy.size.width)
                    case .ended: hover = nil
                    }
                }
                .gesture(SpatialTapGesture().onEnded { tap in
                    let t = time(tap.location.x, proxy.size.width)
                    hover = nil
                    seek?(t)
                })
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(channel.name) graph, \(monitorTime(range.lowerBound)) to \(monitorTime(range.upperBound))")
            }
        }.frame(height: 92)
    }

    private func x(_ time: Double, _ width: CGFloat) -> CGFloat {
        min(width, max(0, width * (time - range.lowerBound) / span))
    }

    @ViewBuilder
    private func rule(_ time: Double, color: Color, size: CGSize) -> some View {
        if range.contains(time) {
            Rectangle().fill(color.opacity(0.74)).frame(width: 1)
                .position(x: x(time, size.width), y: size.height / 2)
        }
    }

    private func time(_ x: CGFloat, _ width: CGFloat) -> Double {
        range.lowerBound + span * min(1, max(0, x / max(1, width)))
    }
}

/// Separate the expensive trace from the moving cursor. One-sample runs stay visible as dots.
private struct MonitorLines: View {
    let first: MonitorSeries?
    let second: MonitorSeries?
    let range: ClosedRange<Double>
    let limits: ClosedRange<Double>

    var body: some View {
        Canvas { context, size in
            let width = size.width, height = size.height
            var grid = Path()
            for i in 0...4 {
                let step = Double(i) / 4
                grid.move(to: CGPoint(x: 0, y: height * step))
                grid.addLine(to: CGPoint(x: width, y: height * step))
                grid.move(to: CGPoint(x: width * step, y: 0))
                grid.addLine(to: CGPoint(x: width * step, y: height))
            }
            context.stroke(grid, with: .color(.secondary.opacity(0.18)), lineWidth: 0.7)
            for (i, series) in [first, second].enumerated() {
                guard let series else { continue }
                let color: Color = i == 0 ? .blue : .orange
                let style = StrokeStyle(lineWidth: 1.6, lineJoin: .round, dash: i == 0 ? [] : [5,3])
                for run in series.plot(in: range, columns: max(1, Int(width))) {
                    var path = Path()
                    var previous: CGPoint?
                    for point in run {
                        let x = (point.time - range.lowerBound) / (range.upperBound - range.lowerBound) * width
                        let y = (limits.upperBound - point.value) / (limits.upperBound - limits.lowerBound) * height
                        guard x.isFinite, y.isFinite else { continue }
                        let location = CGPoint(x: x, y: y)
                        if run.count == 1 {
                            context.fill(Path(ellipseIn: CGRect(x: x - 3, y: y - 3, width: 6, height: 6)), with: .color(color))
                        } else if let previous {
                            if !series.labels.isEmpty { path.addLine(to: CGPoint(x: x, y: previous.y)) }
                            path.addLine(to: location)
                        } else { path.move(to: location) }
                        previous = location
                    }
                    context.stroke(path, with: .color(color), style: style)
                }
            }
        }
    }
}

func monitorNumber(_ value: Double) -> String {
    value.formatted(.number.precision(.fractionLength(0...4)))
}
