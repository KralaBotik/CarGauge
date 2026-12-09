import SwiftUI

struct AutonomousStartSettings: View {
    @Environment(\.gaugePalette) private var palette
    @ObservedObject var model: DashboardModel
    @ObservedObject private var probe = AutonomousStartProbe.shared

    var body: some View {
        GaugeSection(title: "Эксперимент автозапуска") {
            Toggle("Разрешить ожидание адаптера", isOn: Binding(get: { probe.hasConsent }, set: probe.setConsent))
                .tint(palette.operating)
                .accessibilityIdentifier("autonomy-consent")
            Text("Подготовьте испытание на стоянке, когда адаптер недоступен. Обычный опрос остановится. После одного подключения CarGauge проверит температуру и обороты и завершит связь.")
                .font(.footnote)
                .foregroundStyle(palette.muted)
            if probe.hasConsent {
                Button(probe.isEngaged ? "Отменить испытание" : "Подготовить одно испытание") {
                    if probe.isEngaged { probe.cancel() } else { model.armAutonomousProbe() }
                }
                .buttonStyle(GaugeActionStyle())
                .disabled(!model.hasConfiguredAdapter && !probe.isEngaged)
                .accessibilityIdentifier("autonomy-arm")
                Text(probe.status).font(.footnote).foregroundStyle(palette.muted)
            }
            Text("Для запуска карточки одним нажатием добавьте системную кнопку «Запустить приборы» на экран блокировки или в Пункт управления.")
                .font(.footnote)
                .foregroundStyle(palette.muted)
        }
    }
}
