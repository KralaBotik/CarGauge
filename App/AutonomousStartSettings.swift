import SwiftUI
import UIKit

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

    var body: some View {
        HStack(spacing: 12) {
            Button {
                model.automaticMonitoring = !selected
            } label: {
                Text("Ожидать адаптер между поездками")
                    .foregroundStyle(palette.text)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
            StandbySwitch(model: model, selected: selected, tint: palette.operating)
                .fixedSize()
                .frame(minHeight: 44)
        }
        .disabled(!available)
    }
}

/// Hold the same native switch and target throughout a gesture. An unrelated
/// sample must never push a previous value back into an in-flight touch.
private struct StandbySwitch: UIViewRepresentable {
    let model: DashboardModel
    let selected: Bool
    let tint: Color

    @MainActor final class Coordinator: NSObject {
        weak var model: DashboardModel?

        @objc func changed(_ sender: UISwitch) {
            guard let model else { return }
            model.automaticMonitoring = sender.isOn
            // The session policy can reject the change, e.g. after adapter removal.
            if sender.isOn != model.automaticMonitoring {
                sender.setOn(model.automaticMonitoring, animated: false)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UISwitch {
        let control = UISwitch()
        control.accessibilityLabel = "Ожидать адаптер между поездками"
        control.accessibilityIdentifier = "autonomy-consent"
        control.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        return control
    }

    func updateUIView(_ control: UISwitch, context: Context) {
        context.coordinator.model = model
        control.isEnabled = context.environment.isEnabled
        control.onTintColor = UIColor(tint)
        if !control.isTracking && control.isOn != selected {
            control.setOn(selected, animated: false)
        }
    }
}
