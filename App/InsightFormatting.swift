import CarGaugeCore
import SwiftUI

enum InsightFormat {
    static let locale = Locale(identifier: "ru_RU")

    static func value(_ amount: Double?, _ unit: String = "", digits: Int = 1) -> String {
        guard let amount, amount.isFinite else { return "—" }
        let number = amount.formatted(.number.precision(.fractionLength(0...digits)).locale(locale))
        let tiny = amount != 0 && abs(amount) < pow(10.0, -Double(digits)) / 2
        let text = tiny ? (amount < 0 ? "> −" : "< ") + pow(10.0, -Double(digits))
            .formatted(.number.precision(.fractionLength(digits)).locale(locale)) : number
        return unit.isEmpty ? text : text + " " + unit
    }

    static func rubles(_ amount: Double?, estimate: Bool = true) -> String {
        guard let amount else { return "—" }
        return (estimate ? "≈ " : "") + value(amount, "₽", digits: 2)
    }

    static func volume(_ amount: Double?) -> String {
        guard let amount else { return "—" }
        return amount > 0 && amount < 0.1 ? value(amount * 1000, "мл", digits: 0) : value(amount, "л", digits: 2)
    }

    static func duration(_ time: Double?) -> String {
        guard let time, time.isFinite, time >= 0, time < Double(Int.max) else { return "—" }
        return driveDuration(time)
    }

    static func date(_ date: Date, time: Bool = false) -> String {
        let style = Date.FormatStyle(date: .omitted, time: .omitted).day().month(.abbreviated).year().locale(locale)
        return date.formatted(time ? style.hour().minute() : style)
    }

    static func range(_ range: DateInterval?) -> String {
        guard let range else { return "За всё время" }
        let end = max(range.start, range.end - 0.001)
        if Calendar.current.isDate(range.start, inSameDayAs: end) { return date(range.start) }
        return date(range.start) + " – " + date(end)
    }
}

/// Keeps labels and values legible when the user has large type enabled.
struct InsightRow: View {
    let title: String
    let value: String
    @Environment(\.gaugePalette) private var palette
    init(_ title: String, _ value: String) { self.title = title; self.value = value }
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(title).fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                Text(value).fontWeight(.medium).fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).foregroundStyle(palette.muted)
                Text(value).fontWeight(.medium)
            }
        }
        .font(.subheadline).monospacedDigit()
        .accessibilityElement(children: .combine)
    }
}
