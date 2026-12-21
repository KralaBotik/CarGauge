import CarGaugeCore
import Foundation
import SwiftUI

struct GlanceWidgetInstrument: View {
    @Environment(\.colorScheme) private var scheme
    let sample: WidgetSnapshot?
    let containerIsAvailable: Bool
    var isAccessory = false
    var useAppColors = true

    var body: some View {
        Group {
            if isAccessory {
                accessoryFace
            } else {
                instrumentFace
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var instrumentFace: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Температура ОЖ", systemImage: "thermometer.medium")
                .labelStyle(.titleAndIcon)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Spacer(minLength: 4)
            if let sample, let badge = sample.appearance {
                CoolantNumber(temperature: sample.temperature, size: 37, emoji: badge.emoji)
                    .foregroundStyle(ink(badge))
                Text(verbatim: badge.compactTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ink(badge))
                    .lineLimit(2).minimumScaleFactor(0.7)
                if let outside = sample.outside {
                    // Measure both axes at the intrinsic size. An ellipsis in
                    // a number or unit is not a valid compact representation.
                    ViewThatFits(in: [.horizontal, .vertical]) {
                        OutsideCaption(item: outside, compact: true)
                            .font(.caption2).fixedSize()
                        OutsideCaption(item: outside, compact: true, showSymbol: false)
                            .font(.system(size: 10)).fixedSize()
                        Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
                    }
                    .layoutPriority(-1)
                }
                SampleClock(label: "Снимок", date: sample.sampleDate)
                if sample.source == .simulator { testBadge }
            } else {
                Text(unavailableTitle)
                    .font(.subheadline.weight(.semibold))
                if containerIsAvailable {
                    Text("Откройте CarGauge")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Подробнее в CarGauge")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var accessoryFace: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let sample, let badge = sample.appearance {
                HStack(spacing: 4) {
                    CoolantNumber(temperature: sample.temperature, size: 22, emoji: badge.emoji)
                        .foregroundStyle(ink(badge))
                    if sample.source == .simulator { testBadge }
                }
                Text(verbatim: badge.compactTitle)
                    .font(.caption2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.62)
                SampleClock(label: "ОЖ", date: sample.sampleDate)
            } else {
                Text(unavailableTitle).font(.caption.weight(.semibold))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var unavailableTitle: String {
        containerIsAvailable ? "Нет свежих данных" : "Данные недоступны"
    }

    private func ink(_ badge: CoolantBadge) -> Color {
        useAppColors ? badge.tint.color(scheme) : .primary
    }
}

private struct SampleClock: View {
    let label: String
    let date: Date

    var body: some View {
        Text("\(label) \(date, format: .dateTime.hour().minute().second())")
            .font(.caption2)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.72)
    }
}

var testBadge: some View {
    Text("Тестовые данные")
        .font(.caption2.weight(.semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.65)
}

struct InstrumentPalette {
    let scheme: ColorScheme

    var surface: Color {
        scheme == .dark ? Color(red: 0.06, green: 0.11, blue: 0.13) : Color(red: 0.93, green: 0.96, blue: 0.95)
    }

    var reading: Color {
        scheme == .dark ? Color(red: 0.91, green: 0.96, blue: 0.95) : Color(red: 0.07, green: 0.15, blue: 0.16)
    }
}

#if DEBUG
struct GlancePreviewFixture: View {
    @Environment(\.colorScheme) private var scheme
    @State private var mode = Mode.fresh
    private let sampleDate = Date(timeIntervalSince1970: 1_700_000_000)

    private enum Mode: String, CaseIterable, Identifiable {
        case fresh, stale, noGroup
        var id: Self { self }
        var title: String {
            switch self {
            case .fresh: "Свежие"
            case .stale: "Устаревшие"
            case .noGroup: "Без группы"
            }
        }
        var identifier: String {
            switch self {
            case .fresh: "glance-fixture-fresh"
            case .stale: "glance-fixture-stale"
            case .noGroup: "glance-fixture-no-group"
            }
        }
    }

    var body: some View {
        if ProcessInfo.processInfo.arguments.contains("--carplay-layout-fixture") {
            CarPlayLayoutFixture()
        } else {
            legacyPreview
        }
    }

    private var legacyPreview: some View {
        let palette = InstrumentPalette(scheme: scheme)
        let air = OutsideTemperature(celsius: -24, date: sampleDate - 600, source: .city, city: "Миасс")
        let sample = WidgetSnapshot(source: .simulator, temperature: 92, sampleDate: sampleDate, level: .normal, outside: air)
        let evaluationDate = sampleDate.addingTimeInterval(mode == .stale ? 60 : 5)
        let displayed = mode != .noGroup && sample.isCurrent(at: evaluationDate) ? sample : nil
        let state = CarGaugeAttributes.ContentState(coolant: sample.temperature, sampleDate: sampleDate, level: .normal, outside: air)

        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Проверка экранов").font(.title2.bold())
                HStack {
                    ForEach(Mode.allCases) { item in
                        Button(item.title) { mode = item }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier(item.identifier)
                    }
                }
                HStack(alignment: .top, spacing: 16) {
                    GlanceWidgetInstrument(sample: displayed, containerIsAvailable: mode != .noGroup)
                        .padding(12)
                        .frame(width: 152, height: 152, alignment: .leading)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 20))
                        .accessibilityIdentifier("glance-widget")
                    GlanceActivityInstrument(state: state, source: .simulator, isStale: mode == .stale,
                                             isSmall: true, evaluationDate: evaluationDate)
                        .frame(width: 152, height: 152, alignment: .leading)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 20))
                        .accessibilityIdentifier("glance-small-activity")
                }
                GlanceActivityInstrument(state: state, source: .simulator, isStale: mode == .stale,
                                         isSmall: false, evaluationDate: evaluationDate)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 20))
                    .accessibilityIdentifier("glance-lock-activity")
            }
            .padding()
        }
        .accessibilityIdentifier("glance-preview")
    }
}
#endif
