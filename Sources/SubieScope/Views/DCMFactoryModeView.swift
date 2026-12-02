import SSMKit
import SwiftUI

struct DCMFactoryModeView: View {
    @Environment(AppModel.self) private var model
    @Environment(DiagnosticWorkspace.self) private var workspace
    @Environment(SSM4ReferenceSource.self) private var source
    @Environment(\.locale) private var locale
    @Environment(\.openSettings) private var openSettings

    @State private var readTask: Task<Void, Never>?
    @State private var message: String?

    private func wording(_ english: String, _ russian: String) -> String {
        locale.language.languageCode?.identifier == "ru" ? russian : english
    }

    private var unavailableReason: String? {
        if workspace.isShowingSaved { return wording("Return to the current session to read.", "Для чтения вернитесь к текущему сеансу.") }
        if source.isLoading { return wording("Loading SSM4 data…", "Загрузка данных SSM4…") }
        guard let selection = source.selection else {
            return wording("Choose the regional SSM4 XML database in Diagnostic Data settings.",
                           "Выберите региональную базу XML SSM4 в настройках диагностических данных.")
        }
        guard selection.catalog.dcmFactoryModeCheck != nil else {
            return wording("Select the Forester NA 17MY profile with the verified telematics route and subscription definitions.",
                           "Выберите профиль Forester NA 17MY с проверенным маршрутом телематики и определениями статуса подписки.")
        }
        guard source.matchesVIN(model.obdInfo?.vin) else {
            return wording("The connected VIN differs from the selected profile.",
                           "VIN подключённого автомобиля не соответствует выбранному профилю.")
        }
        guard model.connection.isConnected,
              let client = model.obdSession?.client as? DiagnosticOBDClient,
              client.transport is J2534DiagnosticTransport else {
            return wording("Connect using OpenPort 2.0 to read the DCM.",
                           "Для чтения DCM подключитесь через OpenPort 2.0.")
        }
        if model.isRecording {
            return wording("Stop the recording before reading.", "Остановите запись перед чтением.")
        }
        return nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(wording("DCM Factory Mode", "Заводской режим DCM")).font(.title2.bold())
                Text(wording("Read the parked vehicle’s telematics software, subscription status, faults and SSM4 menu conditions.",
                             "На стоящей машине можно прочитать версию ПО, статус подписки, ошибки и условия доступности пункта Set FactoryMode в SSM4."))
                    .foregroundStyle(.secondary)
                HStack {
                    if let readTask {
                        ProgressView().controlSize(.small)
                        Button(wording("Stop", "Остановить")) { readTask.cancel() }
                    } else {
                        Button(wording("Read DCM", "Прочитать DCM"), action: read)
                            .buttonStyle(.borderedProminent)
                            .disabled(unavailableReason != nil)
                    }
                    if !source.isLoading && source.selection?.catalog.dcmFactoryModeCheck == nil {
                        Button(wording("Open Diagnostic Data Settings…", "Настройки диагностических данных…")) {
                            workspace.settingsTab = .definitions
                            openSettings()
                        }
                    }
                }
                if let unavailableReason {
                    Text(unavailableReason).font(.callout).foregroundStyle(.secondary)
                }
                if let message { Text(message).font(.callout).textSelection(.enabled) }
                if let snapshot = workspace.displayed,
                   let report = snapshot.reports.first(where: { $0.section == .checks && $0.id == DCMFactoryModeCheck.reportID }) {
                    if !workspace.isCurrent(snapshot, model: model) {
                        Text(wording("Last recorded reading", "Последний сохранённый результат"))
                            .font(.headline)
                    }
                    DiagnosticReportsView(reports: [report])
                }
                serviceReference
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onDisappear { readTask?.cancel() }
        .onChange(of: model.connectionGeneration) { cancelRead() }
        .onChange(of: source.selection?.id) { cancelRead() }
        .onChange(of: source.isLoading) { if source.isLoading { cancelRead() } }
        .onChange(of: workspace.isShowingSaved) { if workspace.isShowingSaved { cancelRead() } }
    }

    private var serviceReference: some View {
        GroupBox(wording("Subaru service procedure", "Сервисная процедура Subaru")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(wording("Subaru covers 2016–2018 Forester models with a Gen 1 DCM. Verify the installed module, the absence of an active STARLINK subscription and the DCM’s contribution to excessive current draw.",
                             "Бюллетень охватывает Forester 2016–2018 с DCM первого поколения. Сверьте установленный блок, отсутствие действующей подписки STARLINK и вклад DCM в повышенный ток покоя."))
                Text(wording("The DCM must communicate, report Unsubscribed and have no current telematics faults. Factory Mode disables telematics functions. Subaru’s reactivation procedure includes DCM replacement.",
                             "Блок должен выходить на связь, сообщать Unsubscribed и не иметь текущих ошибок телематики. Заводской режим отключает функции телематики. Для их восстановления Subaru предусматривает замену DCM."))
                Text(wording("Save the initial reading with Save Snapshot. After the Subaru service reset and sleep cycle, read the DCM again, confirm Factory status and save a second snapshot.",
                             "Сохраните исходные показания кнопкой «Сохранить снимок». После сервисного сброса Subaru и перехода блока в сон прочитайте DCM снова, подтвердите статус Factory и сохраните второй снимок."))
                Text(wording("After Factory status is confirmed, Subaru specifies disconnecting the overhead SOS/i switch assembly. Pressing i can change the status. Verify the sleeping vehicle’s current draw after service.",
                             "После подтверждения статуса Factory Subaru предписывает отсоединить потолочный блок кнопок SOS и i. Нажатие i может изменить статус. После обслуживания измерьте ток покоя автомобиля."))
                if let url = URL(string: "https://static.nhtsa.gov/odi/tsbs/2024/MC-11010922-0001.pdf") {
                    Link(wording("Subaru bulletin 15-312-23R · November 2024", "Бюллетень Subaru 15-312-23R · ноябрь 2024"), destination: url)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
    }

    private func cancelRead() {
        readTask?.cancel()
        message = nil
    }

    private func read() {
        guard readTask == nil, unavailableReason == nil, let selection = source.selection else { return }
        let generation = model.connectionGeneration
        let context = workspace.context(model: model, source: source)
        message = nil
        readTask = Task {
            defer { readTask = nil }
            do {
                guard !Task.isCancelled, generation == model.connectionGeneration else { return }
                try await model.readDCMFactoryMode(selection: selection) { report in
                    guard !Task.isCancelled, source.selection?.id == selection.id, !source.isLoading,
                          generation == model.connectionGeneration, !workspace.isShowingSaved else { return }
                    workspace.record(report, context: context)
                }
            } catch is CancellationError {
                if generation == model.connectionGeneration && selection.id == source.selection?.id {
                    message = wording("Reading stopped.", "Чтение остановлено.")
                }
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }
}
