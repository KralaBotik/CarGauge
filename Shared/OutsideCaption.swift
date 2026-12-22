import CarGaugeCore
import SwiftUI

/// City forecasts always identify the city. Compact surfaces never silently
/// substitute the home town for the device location.
struct OutsideCaption: View {
    let item: OutsideTemperature
    var compact = false
    var showSymbol = true

    var body: some View {
        let place = item.city.map { compact && $0.count > 9 ? "Город" : $0 } ?? item.caption
        let symbol = showSymbol && item.celsius < 0 && !(compact && item.source == .obd) ? "❄️ " : ""
        Text(verbatim: "\(symbol)\(place) \(item.degrees)")
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .accessibilityLabel(Text(verbatim: "\(item.origin), \(item.degrees)"))
    }
}
