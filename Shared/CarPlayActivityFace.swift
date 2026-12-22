import CarGaugeCore
import Foundation
import SwiftUI

struct GlanceActivityInstrument: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @ScaledMetric(relativeTo: .title) private var temperatureSize: CGFloat = 48
    let state: CarGaugeAttributes.ContentState
    let source: DataSource
    let isStale: Bool
    let isSmall: Bool
    var isIsland = false
    var evaluationDate: Date? = nil

    private var palette: InstrumentPalette { .init(scheme: isIsland ? .dark : scheme) }

    var body: some View {
        Group {
            if let evaluationDate {
                content(at: evaluationDate)
            } else {
                TimelineView(.explicit(state.redrawDates(from: .now))) { clock in
                    content(at: clock.date)
                }
            }
        }
        .padding(.horizontal, isSmall ? 7 : 14)
        .padding(.vertical, isSmall ? 5 : 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func content(at date: Date) -> some View {
        let value = state.temperature(at: date, systemIsStale: isStale)
        let badge = state.visibleBadge(at: date, systemIsStale: isStale)
        let tone = badge?.tint.color(isIsland ? .dark : scheme) ?? palette.reading
        let simulated = source == .simulator
        let air = state.visibleOutside(at: date, systemIsStale: isStale)
        if isSmall {
            GeometryReader { area in
                let diagnostic = state.diagnostics != nil
                let withAir = air != nil && !diagnostic && area.size.height >= 62 && area.size.width >= 148
                let room = max(0, area.size.height - (diagnostic ? 28 : withAir ? 16 : 0))
                let size = min(area.size.width < 185 ? 36 : 43, max(17, room * 0.61))
                VStack(spacing: 1) {
                    HStack(spacing: 5) {
                        readout(value, badge: badge, digits: size)
                        Text(simulated ? "ОЖ · Тест" : "ОЖ")
                            .font(.system(size: diagnostic ? 9 : 11, weight: .medium))
                            .foregroundStyle(palette.reading.opacity(0.86))
                            .lineLimit(1).minimumScaleFactor(0.72)
                            .accessibilityLabel(simulated ? "Температура ОЖ, Тестовые данные" : "Температура ОЖ")
                    }
                    caption(badge, compact: true)
                        .font(.system(size: diagnostic ? 11 : 15, weight: .semibold))
                        .lineLimit(1).minimumScaleFactor(0.57)
                    if withAir, let air {
                        OutsideCaption(item: air, compact: true)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.reading.opacity(0.9))
                    }
                    if let diagnostics = state.diagnostics {
                        diagnosticRow(diagnostics, isFresh: value != nil)
                    }
                }
                .foregroundStyle(tone)
                .frame(width: area.size.width, height: area.size.height)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 12) {
                    readout(value, badge: badge, digits: min(temperatureSize, isIsland ? 37 : 49))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(simulated ? "Температура ОЖ · Тест" : "Температура ОЖ")
                            .font(.caption.weight(.medium)).foregroundStyle(palette.reading.opacity(0.86))
                            .lineLimit(1).minimumScaleFactor(0.7)
                            .accessibilityLabel(simulated ? "Температура ОЖ, Тестовые данные" : "Температура ОЖ")
                        caption(badge, compact: true)
                            .font(.headline).lineLimit(2).minimumScaleFactor(0.64)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let air, !isIsland, state.diagnostics == nil {
                    OutsideCaption(item: air).font(.subheadline)
                        .foregroundStyle(palette.reading.opacity(0.9))
                }
                if let diagnostics = state.diagnostics { diagnosticRow(diagnostics, isFresh: value != nil) }
            }
            .foregroundStyle(tone)
        }
    }

    @ViewBuilder private func readout(_ value: Int?, badge: CoolantBadge?, digits: CGFloat) -> some View {
        if let value, let badge {
            CoolantNumber(temperature: value, size: digits, emoji: badge.emoji)
        } else {
            Text("—").font(.system(size: digits, weight: .semibold))
        }
    }

    private func caption(_ badge: CoolantBadge?, compact: Bool) -> some View {
        Text(verbatim: badge.map { compact ? $0.compactTitle : $0.title } ?? "Нет свежих данных")
            .accessibilityLabel(Text(verbatim: badge?.title ?? "Нет свежих данных"))
    }

    private func diagnosticRow(_ value: CarPlayActivityDiagnostics, isFresh: Bool) -> some View {
        let moment = state.sampleDate.map { $0.formatted(.dateTime.hour().minute().second().locale(locale)) } ?? "—"
        let ble = isFresh ? "BLE: \(value.ble)" : "BLE ранее: \(value.ble)"
        let obd = isFresh ? value.obd : "нет данных"
        return VStack(alignment: .leading, spacing: 1) {
            Text("Замер ОЖ \(moment) · #\(value.publication)")
            Text("\(ble) · OBD: \(obd)")
        }
        .font(isSmall ? .system(size: 10) : .caption)
        .monospacedDigit()
        .foregroundStyle(palette.reading.opacity(0.82))
        .lineLimit(1)
        .minimumScaleFactor(0.68)
    }
}

extension CarPlayActivityState {
    /// Ask for one redraw at expiry. The system controls actual rendering.
    func redrawDates(from now: Date) -> [Date] {
        guard let expiry = coolantExpiresAt, expiry > now else { return [now] }
        var dates = [now]
        if let end = outside?.expires, end > now, end < expiry { dates.append(end) }
        dates.append(expiry.addingTimeInterval(0.01))
        return dates
    }
}

#if DEBUG
struct CarPlayLayoutFixture: View {
    @Environment(\.colorScheme) private var scheme
    @State private var scenario = Scenario.operating
    private let time = Date(timeIntervalSince1970: 1_700_000_000)

    private enum Scenario: String, CaseIterable {
        case operating, warming, warning, hot, idle, missing, stale, diagnosis, fuelExpired, noCoolant, oldCoolant
        case frost, cold, warm, gentle, custom

        var title: String {
            switch self {
            case .frost: "Мороз"
            case .cold: "Холодная"
            case .warm: "Зимой"
            case .gentle: "В пути"
            case .custom: "Свой текст"
            case .operating: "Движение"
            case .warming: "Прогрев"
            case .warning: "Повышение"
            case .hot: "Перегрев"
            case .idle: "Холостой ход"
            case .missing: "Нет расхода"
            case .stale: "Обрыв"
            case .diagnosis: "Диагностика"
            case .fuelExpired: "Расход устарел"
            case .noCoolant: "Нет ОЖ"
            case .oldCoolant: "Замер устарел"
            }
        }

        var coolant: Int? {
            switch self {
            case .frost: -18
            case .cold: 8
            case .warm: 32
            case .gentle: 68
            case .custom: 47
            case .warming: 43
            case .warning: 107
            case .hot, .stale, .oldCoolant: 117
            case .noCoolant: nil
            default: 92
            }
        }

        var level: ThermalLevel {
            switch self {
            case .warning: .warning
            case .hot, .stale, .oldCoolant: .critical
            default: .normal
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Тестовые данные · \(scenario.title)")
                    .font(.caption.weight(.semibold))
                    .accessibilityIdentifier("carplay-fixture-selection")
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 3), spacing: 4) {
                    ForEach(Scenario.allCases, id: \.self) { item in
                        Button { scenario = item } label: {
                            Text(item.title).lineLimit(1).minimumScaleFactor(0.7)
                        }
                        .buttonStyle(.bordered)
                        .font(.caption)
                        .tint(item == scenario ? .accentColor : .secondary)
                        .accessibilityAddTraits(item == scenario ? .isSelected : [])
                        .accessibilityIdentifier("carplay-state-\(item.rawValue)")
                    }
                }
                fixtureCard(width: 240, height: 78)
                    .accessibilityIdentifier("carplay-card-wide")
                fixtureCard(width: 170, height: 78)
                    .accessibilityIdentifier("carplay-card-narrow")
                fixtureCard(width: 240, height: 100)
                    .accessibilityIdentifier("carplay-card-tall")
                GlanceActivityInstrument(state: activity, source: .simulator, isStale: scenario == .stale,
                                         isSmall: false, evaluationDate: time)
                    .background(InstrumentPalette(scheme: scheme).surface, in: RoundedRectangle(cornerRadius: 16))
                    .accessibilityIdentifier("carplay-card-lock")
            }
            .padding()
        }
        .environment(\.locale, Locale(identifier: "ru_RU"))
    }

    private func fixtureCard(width: CGFloat, height: CGFloat) -> some View {
        GlanceActivityInstrument(state: activity, source: .simulator, isStale: scenario == .stale,
                                 isSmall: true, evaluationDate: time)
            .frame(width: width, height: height, alignment: .leading)
            .background(InstrumentPalette(scheme: scheme).surface, in: RoundedRectangle(cornerRadius: 16))
    }

    private var activity: CarPlayActivityState {
        // An older ActivityKit payload may contain current fuel and history even
        // when coolant has expired. Neither can make the temperature current.
        let fuel: CarPlayFuelReading? = scenario == .missing ? nil
            : CarPlayFuelReading(value: scenario == .idle ? 0.8 : 7.4,
                                 unit: scenario == .idle ? .litresPerHour : .litresPer100km,
                                 observedAt: time - 2, expiresAt: time + (scenario == .fuelExpired ? -1 : 7))
        let diagnostics: CarPlayActivityDiagnostics? = scenario == .diagnosis
            ? .init(publication: 42, ble: "Подключён", obd: "Есть ответ") : nil
        let air = ProcessInfo.processInfo.arguments.contains("--outside-fixture-ecu")
            ? OutsideTemperature(celsius: -18, date: time - 2, source: .obd)
            : OutsideTemperature(celsius: -24, date: time - 600, source: .city, city: "Миасс")
        return .init(coolant: scenario.coolant, sampleDate: time - (scenario == .oldCoolant ? 40 : 2),
                     level: scenario.level, fuel: fuel,
                     temperaturePoints: [.init(ageSeconds: 2, value: 92, startsSegment: true)],
                     fuelPoints: [.init(ageSeconds: 2, value: 7.4, startsSegment: true)],
                     diagnostics: diagnostics, badge: scenario == .custom ? .longFixture : nil, outside: air)
    }
}
#endif
