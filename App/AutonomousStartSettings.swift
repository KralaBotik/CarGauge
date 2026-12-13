import SwiftUI

struct AutonomousStartSettings: View {
    @Environment(\.gaugePalette) private var palette
    @ObservedObject var model: DashboardModel

    var body: some View {
        GaugeSection(title: "Автоматический мониторинг") {
            Toggle("Ожидать адаптер между поездками", isOn: $model.automaticMonitoring)
                .tint(palette.operating)
                .disabled(model.monitoringTargetID == nil)
                .accessibilityIdentifier("autonomy-consent")
            #if DEBUG
            if model.drive.isFixture {
                Text("Тест · \(model.carPlayDiagnosticSession.uuidString) · \(model.history.count)")
                    .font(.caption2)
                    .accessibilityIdentifier("autonomy-session")
            }
            #endif
            Group {
                if !model.hasConfiguredAdapter {
                    Text("Сначала подключите адаптер и дождитесь показаний.")
                } else if model.automaticMonitoring && !model.isRunning {
                    Text(model.status)
                } else {
                    Text("Текущая поездка продолжится. После остановки даём адаптеру 35 минут на сон. Если следующая проверка не подтвердит запуск, возобновите измерения вручную.")
                }
                Text("iOS может ограничить работу в фоне. Для новой карточки CarPlay добавьте кнопку «Запустить приборы» на экран блокировки или в Пункт управления.")
            }
            .font(.footnote)
            .foregroundStyle(palette.muted)
        }
    }
}
