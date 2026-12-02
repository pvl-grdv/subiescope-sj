import AppKit
import SSMKit
import SwiftUI

struct OpenPortCardPreparation: View {
    @Environment(\.locale) private var locale
    @State private var message: String?

    private var russian: Bool { locale.language.languageCode?.identifier == "ru" }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                prepare()
            } label: {
                Label(russian ? "Подготовить microSD для OP2…" : "Prepare OP2 microSD…",
                      systemImage: "sdcard")
            }
            .buttonStyle(.borderless)
            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private func prepare() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = russian ? "Создать logcfg.txt" : "Create logcfg.txt"
        panel.message = russian
            ? "Выберите корень microSD или папку для подготовки. Профиль записывает напряжение питания OP2 при работе без USB."
            : "Choose the microSD root or a staging folder. This profile records the OP2 supply voltage while USB is disconnected."
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        let scoped = directory.startAccessingSecurityScopedResource()
        defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
        do {
            let file = try OpenPortStandalone.prepareADC(in: directory)
            message = russian ? "Профиль создан: \(file.path)" : "Profile created: \(file.path)"
        } catch {
            message = error.localizedDescription
        }
    }
}
