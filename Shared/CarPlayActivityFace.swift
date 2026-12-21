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
        let temperature = state.temperature(at: date, systemIsStale: isStale)
        if isSmall {
            GeometryReader { area in
                let compact = area.size.width < 190
                let availableHeight = max(0, area.size.height - (state.diagnostics == nil ? 0 : 28))
                let size = min(compact ? 38 : 50, availableHeight * 0.78)
                face(temperature, digits: max(20, size), narrow: compact)
                    .frame(width: area.size.width, height: area.size.height)
            }
        } else {
            face(temperature, digits: min(temperatureSize, isIsland ? 40 : 56), narrow: false)
        }
    }

    private func face(_ temperature: Int?, digits: CGFloat, narrow: Bool) -> some View {
        let tint = temperature == nil ? palette.reading.opacity(0.82) : palette.tone(for: state.level)
        let compact = isSmall && state.diagnostics != nil
        let heading = narrow || (isSmall && source == .simulator) ? "Темп. ОЖ" : "Температура ОЖ"
        let labelSize: CGFloat = narrow ? 14 : 16
        let statusFont = Font.system(size: compact ? 12 : labelSize, weight: .bold)
        let statusText = status(for: temperature)
        return VStack(alignment: .leading, spacing: isSmall ? 2 : 5) {
            HStack(spacing: isSmall ? 6 : 12) {
                Group {
                    if let temperature {
                        CoolantNumber(temperature: temperature, size: digits)
                    } else {
                        Text("—").font(.system(size: digits, weight: .semibold))
                    }
                }
                .foregroundStyle(tint)
                .frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: compact ? 1 : 3) {
                    Text(source == .simulator ? "\(heading) · Тест" : heading)
                        .accessibilityLabel(source == .simulator ? "Температура ОЖ, Тестовые данные" : "Температура ОЖ")
                        .font(isSmall ? .system(size: compact ? 10 : 12, weight: .medium) : .subheadline)
                        .foregroundStyle(palette.reading.opacity(0.82))
                        .lineLimit(1)
                    Text(statusText)
                        .font(isSmall ? statusFont : .headline)
                        .foregroundStyle(tint)
                        .lineLimit((temperature == nil || narrow) && !compact ? 2 : 1)
                        .accessibilityLabel(temperature == nil ? "Нет свежих данных" : statusText)
                }
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let diagnostics = state.diagnostics {
                diagnosticRow(diagnostics, isFresh: temperature != nil)
            }
        }
    }

    private func status(for temperature: Int?) -> String {
        guard temperature != nil else {
            return isSmall && state.diagnostics != nil ? "Нет данных" : "Нет свежих данных"
        }
        switch state.level {
        case .normal:
            guard let guide = state.guide else { return "Замер" }
            switch guide.stage(for: temperature, alert: .normal) {
            case .warming: return "Цель \(guide.goal) °C"
            case .reached: return "Цель достигнута"
            case .operating: return "Рабочая"
            default: return "Замер"
            }
        case .warning: return "Повышена"
        case .critical: return "Перегрев"
        }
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
        return [now, expiry.addingTimeInterval(0.01)]
    }
}

#if DEBUG
struct CarPlayLayoutFixture: View {
    @Environment(\.colorScheme) private var scheme
    @State private var scenario = Scenario.operating
    private let time = Date(timeIntervalSince1970: 1_700_000_000)

    private enum Scenario: String, CaseIterable {
        case operating, warming, warning, hot, idle, missing, stale, diagnosis, fuelExpired, noCoolant, oldCoolant

        var title: String {
            switch self {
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
        return .init(coolant: scenario.coolant, sampleDate: time - (scenario == .oldCoolant ? 40 : 2),
                     level: scenario.level, fuel: fuel,
                     temperaturePoints: [.init(ageSeconds: 2, value: 92, startsSegment: true)],
                     fuelPoints: [.init(ageSeconds: 2, value: 7.4, startsSegment: true)],
                     diagnostics: diagnostics, guide: CoolantGuide())
    }
}
#endif
