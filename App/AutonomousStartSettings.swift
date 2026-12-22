import SwiftUI

struct AutonomousStartSettings: View {
    @Environment(\.gaugePalette) private var palette
    @ObservedObject var model: DashboardModel

    var body: some View {
        GaugeSection(title: "Автоматический мониторинг") {
            StandbyRow(model: model, selected: model.automaticMonitoring,
                       available: model.monitoringTargetID != nil)
                .equatable()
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
                    Text("После остановки даём адаптеру 35 минут на сон. Подключение CarPlay с настроенной автоматизацией может возобновить проверку раньше.")
                }
                if model.hasConfiguredAdapter && model.automaticMonitoring {
                    Text("Включите «Автоматическая Live Activity». Один раз в «Командах» создайте автоматизацию CarPlay → Подключается → Немедленный запуск → CarGauge → «Возобновить поездку». Ручная остановка запрещает автозапуск.")
                }
                Text("Если iOS не показала карточку, используйте кнопку «Запустить приборы» с экрана блокировки.")
            }
            .font(.footnote)
            .foregroundStyle(palette.muted)
        }
    }
}

// Keep the native control stable during a touch. Live readings and the DEBUG
// sample counter update the surrounding view, independently of consent.
private struct StandbyRow: View, Equatable {
    @Environment(\.gaugePalette) private var palette
    let model: DashboardModel
    let selected: Bool
    let available: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.selected == rhs.selected && lhs.available == rhs.available
    }

    private let title = "Ожидать адаптер между поездками"

    var body: some View {
        // One hit target for the entire row, including the switch. Never
        // synchronise a tracking UIKit control from a previous SwiftUI pass.
        Button {
            model.automaticMonitoring.toggle()
        } label: {
            HStack(spacing: 12) {
                Text(title)
                    .foregroundStyle(palette.text)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Toggle(title, isOn: .constant(selected))
                    .labelsHidden()
                    .tint(palette.operating)
                    .fixedSize()
                    .allowsHitTesting(false)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(title, isOn: Binding(
                get: { model.automaticMonitoring },
                set: { model.automaticMonitoring = $0 }
            ))
            .disabled(!available)
            .accessibilityIdentifier("autonomy-consent")
        }
        .disabled(!available)
    }
}
