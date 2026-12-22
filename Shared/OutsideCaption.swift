import CarGaugeCore
import SwiftUI

struct WeatherCredit: View {
    var body: some View {
        Link("Open-Meteo", destination: URL(string: "https://open-meteo.com/")!)
            .underline()
    }
}

/// City forecasts always identify the city. Compact surfaces never silently
/// substitute the home town for the device location.
struct OutsideCaption: View {
    let item: OutsideTemperature
    var compact = false
    var showSymbol = true

    var body: some View {
        let place = item.city.map { compact && $0.count > 9 ? "Город" : $0 } ?? item.caption
        let symbol = showSymbol && item.celsius < 0 && !(compact && item.source == .obd) ? "❄️ " : ""
        HStack(spacing: compact ? 3 : 6) {
            Text(verbatim: "\(symbol)\(place) \(item.degrees)")
                .monospacedDigit()
                .accessibilityLabel(Text(verbatim: "\(item.origin), \(item.degrees)"))
            if item.source != .obd {
                WeatherCredit()
                    .font(compact ? .system(size: 10) : .caption)
                    .layoutPriority(1)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }
}
