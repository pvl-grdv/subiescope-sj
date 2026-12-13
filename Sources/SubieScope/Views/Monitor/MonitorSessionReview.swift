import SSMKit
import SwiftUI

struct MonitorSessionReview: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var workspace: MonitorWorkspace
    let trips: [MonitorRecording]
    @State private var threshold = 100

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("CAN and module replies").font(.title2.bold())
                Spacer()
                Picker("Max separation", selection: $threshold) {
                    ForEach([5, 10, 15, 20, 25, 50, 100], id: \.self) { ms in Text("\(ms) ms").tag(ms) }
                }.fixedSize()
            }
            Text("Nearest frame on the same adapter clock. Δt is CAN time minus reply time. The period is the median interval of that CAN signal. The time filter is for review only.")
                .font(.callout).foregroundStyle(.secondary)
            List {
                ForEach(trips.indices, id: \.self) { i in
                    let trip = trips[i]
                    let pairs = trip.pairs.filter { abs($0.offsetMicroseconds) <= threshold * 1000 }
                    Section("\(i == 0 ? "A" : "B") · \(trip.name) · \(pairs.count) of \(trip.pairs.count) pairs") {
                        ForEach(trip.warnings, id: \.self) { warning in
                            Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        }
                        ForEach(pairs.indices, id: \.self) { j in
                            let pair = pairs[j]
                            pairRow(pair, trip)
                        }
                    }
                    if !trip.rejected.isEmpty {
                        Section("Unsuccessful readings · \(trip.rejected.count)") {
                            ForEach(trip.rejected) { entry in
                                Text([entry.ecuFamily, entry.diagnosticCode, entry.readSetStatus, entry.text]
                                    .compactMap { $0 }.joined(separator: " · ")).textSelection(.enabled)
                            }
                        }
                    }
                }
            }.listStyle(.inset)
            HStack {
                Text("The two trips are checked independently.").foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 700, height: 530)
    }

    private func pairRow(_ pair: MonitorPair, _ trip: MonitorRecording) -> some View {
        let reference = trip.channels.first { $0.id == pair.referenceID }
        let channel = trip.channels.first { $0.id == pair.channelID }
        let period = reference?.stats.medianInterval.map { "\(monitorNumber($0 * 1000)) ms" } ?? "—"
        let delta = monitorNumber(Double(pair.offsetMicroseconds) / 1000)
        return HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(pair.family) · \(pair.did)  ↔  \(pair.reference)").fontWeight(.medium)
                Text("ECU \(monitorNumber(pair.diagnostic.value)) · CAN \(monitorNumber(pair.broadcast.value)) \(pair.unit)    Δt \(delta) ms · Period \(period)")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                Text("Journal line \(pair.diagnostic.line) · Frame line \(pair.broadcast.line)").font(.caption2)
            }
            Spacer()
            Button("Show") {
                var chosen = workspace.selectedTrips
                for item in [reference, channel].compactMap({ $0 }) {
                    chosen.removeAll { $0.id == item.id }
                    chosen.insert(item.channel, at: 0)
                }
                workspace.selectedTrips = chosen
                workspace.focus = pair.diagnostic.time
                workspace.marker = nil
                dismiss()
            }
        }.padding(.vertical, 4)
    }
}
