import SSMKit
import SwiftUI

struct DashboardTirePressureCard: View {
    @Environment(AppModel.self) private var model
    @Environment(DiagnosticWorkspace.self) private var workspace
    @Environment(\.locale) private var locale

    private var isRussian: Bool { locale.language.languageCode?.identifier == "ru" }

    private var reading: SSM4TirePressureReading? {
        guard let snapshot = workspace.latest, workspace.isCurrent(snapshot, model: model) else { return nil }
        return SSM4TirePressureReading(snapshot: snapshot)
    }

    var body: some View {
        let reading = reading
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    ForEach(0..<4) { index in
                        let pressure = reading?.pressureKPa[index]
                        VStack(alignment: .leading, spacing: 3) {
                            Text(isRussian ? "Слот \(index + 1)" : "Slot \(index + 1)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(pressure.map(formattedPressure) ?? "—")
                                .font(.title3.weight(.medium).monospacedDigit())
                                .accessibilityLabel(pressure.map(formattedPressure) ?? (isRussian ? "Нет данных" : "Unavailable"))
                        }
                        .accessibilityElement(children: .combine)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                HStack {
                    if let reading {
                        let date = reading.capturedAt.formatted(.dateTime.day().month().hour().minute().locale(locale))
                        Text(isRussian ? "Последняя проверка · \(date)" : "Last check · \(date)")
                    } else {
                        Text(isRussian ? "Считайте давление после поездки на стоянке." : "Read the pressures while parked after a drive.")
                    }
                    Spacer()
                    Button(isRussian ? "Открыть проверку" : "Open Check") {
                        if workspace.isShowingSaved { workspace.closeSnapshot() }
                        workspace.navigation.checksPage = DiagnosticChecksPage.tirePressure.rawValue
                        model.section = .recipes
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
        } label: {
            Label(DiagnosticChecksPage.tirePressure.title(in: locale), systemImage: "tirepressure")
        }
    }

    private func formattedPressure(_ kPa: Double) -> String {
        let value = (kPa / 100).formatted(.number.precision(.fractionLength(2)).locale(locale))
        return isRussian ? "\(value) бар" : "\(value) bar"
    }
}
