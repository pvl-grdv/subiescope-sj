import SSMKit
import SwiftUI

struct ChargingVoltageGauges: View {
    let measurements: [DiagnosticSnapshot.Measurement]
    private let scale = 8.0...16.0

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
            ForEach(SSM4ChargingCheck.VoltageSource.allCases, id: \.self) { source in
                let value = source.value(in: measurements)
                let label = sourceTitle(source)
                let reading = value.map { $0.formatted(.number.precision(.fractionLength(2...3))) + " V" }
                VStack(spacing: 4) {
                    Text(label)
                        .font(.callout.weight(.medium))
                    ZStack(alignment: .bottom) {
                        ArcGauge(value: value, range: scale, peak: nil, tint: .accentColor, showsNeedle: true)
                        Text(reading ?? "–")
                            .font(.title3.weight(.semibold).monospacedDigit())
                    }
                    .frame(height: 95)
                    HStack {
                        Text("8 V")
                        Spacer()
                        Text("16 V")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(12)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityValue(reading ?? "No reading")
                .accessibilityIdentifier(source.rawValue)
            }
        }
    }

    private func sourceTitle(_ source: SSM4ChargingCheck.VoltageSource) -> LocalizedStringKey {
        switch source {
        case .batteryTerminals: "Battery Terminals (ECU)"
        case .engineECU: "Engine ECU Supply"
        case .openPort: "OpenPort Supply"
        }
    }
}
