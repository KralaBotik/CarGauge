import SwiftUI
import WidgetKit

struct StartMonitoringControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "CarGauge.StartMonitoring") {
            ControlWidgetButton(action: StartMonitoringIntent()) {
                Label("Запустить приборы", systemImage: "gauge.with.dots.needle.67percent")
            }
        }
        .displayName("Запустить приборы")
        .description("Подключает CarGauge к настроенному адаптеру и запускает Live Activity при свежей телеметрии.")
    }
}
