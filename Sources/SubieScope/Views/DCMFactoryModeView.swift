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
                Label(wording("Read only · The DCM mode will stay unchanged.",
                              "Только чтение · Режим DCM не изменится."), systemImage: "lock")
                    .foregroundStyle(.secondary)
                Text(wording("Park before reading. Check software, subscription, faults and SSM4 menu conditions. A completed read saves a copy of the session.",
                             "На стоянке проверьте версию ПО, подписку, ошибки и условия меню SSM4. После полного чтения приложение сохранит копию сеанса."))
                if source.selection?.catalog.dcmFactoryModeCheck?.includesSignalAndVoltage == true {
                    Text(wording("Includes cellular signal and voltage at the DCM. Sleep current requires a separate meter.",
                                 "Также измеряются уровень сотового сигнала и напряжение на DCM. Для тока покоя нужен отдельный прибор."))
                        .font(.callout).foregroundStyle(.secondary)
                }
                HStack {
                    if let readTask {
                        ProgressView().controlSize(.small)
                        Button(wording("Stop", "Остановить")) { readTask.cancel() }
                    } else {
                        Button(wording("Read DCM & Save", "Прочитать DCM и сохранить"), action: read)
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
                if readTask == nil, let snapshot = workspace.displayed,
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
        DisclosureGroup(wording("Subaru service procedure", "Сервисная процедура Subaru")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(wording("Subaru covers 2016–2018 Forester models with a Gen 1 DCM. Verify the installed module, the absence of an active STARLINK subscription and the DCM’s contribution to excessive current draw.",
                             "Бюллетень охватывает Forester 2016–2018 с DCM первого поколения. Сверьте установленный блок, отсутствие действующей подписки STARLINK и вклад DCM в повышенный ток покоя."))
                Text(wording("The DCM must communicate, report Unsubscribed and have no current telematics faults. Meeting the two menu conditions does not establish reset support on this interface.",
                             "Блок должен выходить на связь, сообщать Unsubscribed и не иметь текущих ошибок телематики. Даже если оба условия меню выполнены, поддержка сброса через этот адаптер остаётся непроверенной."))
                Text(wording("Factory Mode disables telematics. Bulletin 15-312-23R lists module replacement for reactivation. A separate 4G program covers some previously reset modules.",
                             "Заводской режим отключает телематику. Для восстановления по бюллетеню 15-312-23R предусмотрена замена блока. Отдельная программа перехода на 4G охватывает часть ранее сброшенных блоков."))
                Text(wording("After service and DCM sleep, confirm Factory with a fresh reading. Follow Subaru’s SOS/i switch instructions. Pressing i can change the status.",
                             "После обслуживания и засыпания DCM проверьте статус Factory новым чтением. Учитывайте указания Subaru для кнопок SOS/i. Нажатие i может изменить статус."))
                if let url = URL(string: "https://static.nhtsa.gov/odi/tsbs/2024/MC-11010922-0001.pdf") {
                    Link(wording("Subaru bulletin 15-312-23R · November 2024", "Бюллетень Subaru 15-312-23R · ноябрь 2024"), destination: url)
                }
                if let url = URL(string: "https://static.nhtsa.gov/odi/tsbs/2025/MC-11013550-0001.pdf#page=3") {
                    Link(wording("Subaru bulletin 15-317-24R · January 2025", "Бюллетень Subaru 15-317-24R · январь 2025"), destination: url)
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
                var completed: DiagnosticSnapshot.Report?
                try await model.readDCMFactoryMode(selection: selection) { report in
                    guard !Task.isCancelled, source.selection?.id == selection.id, !source.isLoading,
                          generation == model.connectionGeneration, !workspace.isShowingSaved else { return }
                    workspace.record(report, context: context)
                    completed = report
                }
                guard !Task.isCancelled, generation == model.connectionGeneration,
                      selection.id == source.selection?.id, !source.isLoading, !workspace.isShowingSaved,
                      let completed else { return }
                guard completed.note == nil, let latest = workspace.latest,
                      workspace.isCurrent(latest, model: model), latest.reports.contains(completed) else {
                    message = wording("No automatic copy was saved. Review the readings and any warnings before saving manually.",
                                      "Копия не сохранена автоматически. Проверьте показания и предупреждения перед сохранением вручную.")
                    return
                }
                workspace.saveLatest()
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
