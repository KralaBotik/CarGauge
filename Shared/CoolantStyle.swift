import CarGaugeCore
import SwiftUI

extension CoolantTint {
    func color(_ scheme: ColorScheme) -> Color {
        let hex = rgb(dark: scheme == .dark)
        return Color(.sRGB, red: Double(hex >> 16) / 255, green: Double((hex >> 8) & 255) / 255,
                     blue: Double(hex & 255) / 255)
    }
}

/// Emoji stays an independent native glyph when digits scale down.
struct CoolantNumber: View {
    let temperature: Int
    let size: CGFloat
    let emoji: String

    var body: some View {
        let number = String(temperature).replacingOccurrences(of: "-", with: "−")
        let digits = Text(verbatim: number)
            .font(.system(size: size, weight: .semibold)).monospacedDigit()
        let unit = Text("°C").font(.system(size: size * 0.48, weight: .medium))
        HStack(spacing: size * 0.18) {
            Text(verbatim: emoji).font(.system(size: size * 0.66))
                .fixedSize()
            Text("\(digits) \(unit)").lineLimit(1).minimumScaleFactor(0.52)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(emoji) \(temperature) °C"))
    }
}

#if DEBUG
extension CoolantBadge {
    static let longFixture = CoolantBadge("👩🏼‍🔧", "Прогреваемся после долгой зимней стоянки у дома",
                                         .violet, shortTitle: "Плавный прогрев")
}
#endif
