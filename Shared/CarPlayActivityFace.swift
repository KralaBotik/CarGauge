import CarGaugeCore
import Foundation
import SwiftUI

struct GlanceActivityInstrument: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @ScaledMetric(relativeTo: .title) private var temperatureSize: CGFloat = 39
    @ScaledMetric(relativeTo: .title2) private var fuelSize: CGFloat = 30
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
                TimelineView(.explicit(state.redrawDates(from: .now))) { context in
                    content(at: context.date)
                }
            }
        }
        .padding(.horizontal, isSmall ? 7 : 12)
        .padding(.vertical, isSmall ? 5 : 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func content(at now: Date) -> some View {
        let temperature = state.temperature(at: now, systemIsStale: isStale)
        let fuel = state.currentFuel(at: now, systemIsStale: isStale)
        return VStack(alignment: .leading, spacing: isSmall ? 3 : 5) {
            if state.diagnostics == nil {
                ViewThatFits {
                    columns(temperature: temperature, fuel: fuel, charts: true)
                        .frame(minWidth: 222)
                    compactMetrics(temperature: temperature, fuel: fuel)
                }
            } else {
                compactMetrics(temperature: temperature, fuel: fuel)
            }
            if temperature == nil && fuel == nil {
                Text("Нет свежих данных")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            } else if let alert = temperature.flatMap({ _ in state.level.glanceTitle }) {
                Text(alert)
                    .font(.caption2.bold())
                    .foregroundStyle(palette.tone(for: state.level))
            }
            if let diagnostics = state.diagnostics {
                diagnosticRow(diagnostics, hasFreshData: temperature != nil || fuel != nil)
            }
            if source == .simulator { testBadge.foregroundStyle(.secondary) }
        }
    }

    private func compactMetrics(temperature: Int?, fuel: CarPlayFuelReading?) -> some View {
        ViewThatFits {
            columns(temperature: temperature, fuel: fuel, charts: false)
                .frame(minWidth: 136)
            VStack(alignment: .leading, spacing: 5) {
                temperatureColumn(temperature, compact: true, charts: false)
                fuelColumn(fuel, compact: true, charts: false)
            }
        }
    }

    private func columns(temperature: Int?, fuel: CarPlayFuelReading?, charts: Bool) -> some View {
        HStack(alignment: .top, spacing: charts ? 10 : 4) {
            temperatureColumn(temperature, compact: !charts, charts: charts)
                .frame(idealWidth: charts ? 115 : nil, maxWidth: charts ? .infinity : nil, alignment: .leading)
                .frame(width: charts ? nil : 61, alignment: .leading)
            Rectangle()
                .fill(Color.primary.opacity(0.14))
                .frame(width: 1, height: charts ? 31 : 25)
                .padding(.top, 4)
                .accessibilityHidden(true)
            fuelColumn(fuel, compact: !charts, charts: charts)
                .frame(idealWidth: charts ? 104 : nil, maxWidth: charts ? .infinity : nil, alignment: .leading)
                .frame(width: charts ? nil : 66, alignment: .leading)
        }
    }

    private func temperatureColumn(_ value: Int?, compact: Bool, charts: Bool) -> some View {
        let tint = value == nil ? Color.secondary : palette.tone(for: state.level)
        return VStack(alignment: .leading, spacing: 3) {
            Text(compact ? "Темп. ОЖ" : "Температура ОЖ")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.66)
                .accessibilityLabel("Температура ОЖ")
            CarPlayMetric(value: value.map(String.init) ?? "—", unit: "°C",
                          size: temperatureSize * (compact ? 0.69 : 1), tint: tint)
            if charts, value != nil, !state.temperaturePoints.isEmpty {
                CarPlaySparkline(points: state.temperaturePoints, window: Int(CarPlayActivityState.temperatureWindow),
                                  minimumSpan: 18, tint: tint)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func fuelColumn(_ reading: CarPlayFuelReading?, compact: Bool, charts: Bool) -> some View {
        let tint = reading == nil ? Color.secondary : palette.fuel
        return VStack(alignment: .leading, spacing: 3) {
            Text("Мгн. расход")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.66)
                .accessibilityLabel("Мгновенный расход")
            CarPlayMetric(value: reading.map { $0.approximation(locale: locale) } ?? "—",
                          unit: reading?.unit.title, size: fuelSize * (compact ? 0.68 : 1), tint: tint)
            if charts, let reading, !state.fuelPoints.isEmpty {
                CarPlaySparkline(points: state.fuelPoints, window: Int(CarPlayActivityState.fuelWindow),
                                  minimumSpan: reading.unit == .litresPerHour ? 1.5 : 6,
                                  tint: tint)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func diagnosticRow(_ value: CarPlayActivityDiagnostics, hasFreshData: Bool) -> some View {
        let moment = state.sampleDate.map { $0.formatted(.dateTime.hour().minute().second().locale(locale)) } ?? "—"
        let transport = "BLE: \(value.ble)"
        let response = "OBD: \(hasFreshData ? value.obd : "нет свежих показаний")"
        return VStack(alignment: .leading, spacing: 2) {
            Text("Замер ОЖ \(moment) · #\(value.publication)")
            ViewThatFits(in: .horizontal) {
                Text("\(transport) · \(response)").fixedSize()
                VStack(alignment: .leading, spacing: 1) {
                    Text(transport)
                    Text(response)
                }
            }
        }
        .font(.caption2)
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }
}

private extension CarPlayFuelReading {
    func approximation(locale: Locale) -> String {
        "≈" + value.formatted(.number.precision(.fractionLength(1)).locale(locale))
    }
}

private struct CarPlayMetric: View {
    let value: String
    let unit: String?
    let size: CGFloat
    let tint: Color

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                digits
                unitLabel
            }
            VStack(alignment: .leading, spacing: 0) {
                digits
                unitLabel
            }
        }
        .foregroundStyle(tint)
    }

    private var digits: some View {
        Text(value)
            .font(.system(size: size, weight: .semibold))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.50)
    }

    @ViewBuilder private var unitLabel: some View {
        if let unit {
            Text(unit)
                .font(.caption2.weight(.medium))
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

private struct CarPlaySparkline: View {
    let points: [CarPlayChartPoint]
    let window: Int
    let minimumSpan: Double
    let tint: Color

    var body: some View {
        Canvas { context, size in
            let visible = points.filter { $0.value.isFinite && (0...window).contains($0.ageSeconds) }
                .sorted { $0.ageSeconds > $1.ageSeconds }
            guard size.width > 2, size.height > 4,
                  let bottom = visible.map(\.value).min(), let top = visible.map(\.value).max() else { return }
            let span = max(minimumSpan, top - bottom)
            let lower = bottom - (span - (top - bottom)) / 2
            let width = size.width - 2
            let height = size.height - 4
            var stroke = Path()
            var dots = Path()
            var started = false
            for point in visible {
                let x = width * CGFloat(1 - Double(point.ageSeconds) / Double(window)) + 1
                let y = height * CGFloat(1 - (point.value - lower) / span) + 2
                let position = CGPoint(x: x, y: y)
                if !started || point.startsSegment {
                    stroke.move(to: position)
                    dots.addEllipse(in: CGRect(x: x - 1, y: y - 1, width: 2, height: 2))
                } else {
                    stroke.addLine(to: position)
                }
                started = true
            }
            context.fill(dots, with: .color(tint))
            context.stroke(stroke, with: .color(tint), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
        .frame(height: 15)
        .accessibilityHidden(true)
    }
}

extension CarPlayActivityState {
    /// Request a redraw only at boundaries. ActivityKit may draw on a different schedule.
    func redrawDates(from now: Date) -> [Date] {
        let boundaries = [coolantExpiresAt, fuel?.expiresAt]
            .compactMap { $0?.addingTimeInterval(0.01) }.filter { $0 > now }
        return [now] + Set(boundaries).sorted()
    }
}

#if DEBUG
struct CarPlayLayoutFixture: View {
    @Environment(\.colorScheme) private var scheme
    @State private var scenario = Scenario.warmup
    @State private var concept = Concept.priority
    private let time = Date(timeIntervalSince1970: 1_700_000_000)

    private enum Concept: String, CaseIterable {
        case equal, priority, banner

        var title: String {
            switch self {
            case .equal: "Равные колонки"
            case .priority: "Приоритет ОЖ"
            case .banner: "Температура сверху"
            }
        }
    }

    private enum Scenario: String, CaseIterable {
        case warmup, hot, idle, missing, stale, diagnosis, fuelExpired

        var title: String {
            switch self {
            case .warmup: "Прогрев"
            case .hot: "Перегрев"
            case .idle: "Холостой ход"
            case .missing: "Нет расхода"
            case .stale: "Обрыв"
            case .diagnosis: "Диагностика"
            case .fuelExpired: "Расход устарел"
            }
        }
    }

    var body: some View {
        let palette = InstrumentPalette(scheme: scheme)
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("CarPlay · тестовые данные").font(.headline)
                selector("Варианты", items: Concept.allCases, selected: concept, title: \.title, group: "concept") { concept = $0 }
                selector("Сценарии", items: Scenario.allCases, selected: scenario, title: \.title, group: "state") { scenario = $0 }
                fixtureCard(width: 284, height: 137, palette: palette)
                    .accessibilityIdentifier("carplay-card-wide")
                fixtureCard(width: 152, height: 128, palette: palette)
                    .accessibilityIdentifier("carplay-card-narrow")
            }
            .padding()
        }
        .environment(\.locale, Locale(identifier: "ru_RU"))
    }

    private func selector<Item: RawRepresentable & Hashable>(_ label: String, items: [Item], selected: Item,
                title: KeyPath<Item, String>, group: String, select: @escaping (Item) -> Void) -> some View
        where Item.RawValue == String {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2.weight(.semibold))
            ScrollView(.horizontal) {
                HStack(spacing: 5) {
                    ForEach(items, id: \.self) { item in
                        Button(item[keyPath: title]) { select(item) }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            .accessibilityAddTraits(item == selected ? .isSelected : [])
                            .accessibilityIdentifier("carplay-\(group)-\(item.rawValue)")
                    }
                }
            }
            .accessibilityIdentifier("carplay-\(group)-strip")
        }
    }

    private func fixtureCard(width: CGFloat, height: CGFloat, palette: InstrumentPalette) -> some View {
        Group {
            if concept == .priority {
                GlanceActivityInstrument(state: activity, source: .simulator, isStale: scenario == .stale,
                                         isSmall: true, evaluationDate: time)
            } else {
                alternativeFace(palette)
            }
        }
        .frame(width: width, height: height, alignment: .leading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 16))
    }

    private func alternativeFace(_ palette: InstrumentPalette) -> some View {
        let coolant = activity.temperature(at: time, systemIsStale: scenario == .stale)
        let fuel = activity.currentFuel(at: time, systemIsStale: scenario == .stale)
        let temperature = CarPlayMetric(value: coolant.map(String.init) ?? "—", unit: "°C",
                                        size: concept == .equal ? 27 : 36, tint: palette.tone(for: activity.level))
        let consumption = CarPlayMetric(value: fuel.map { $0.approximation(locale: Locale(identifier: "ru_RU")) } ?? "—",
                                        unit: fuel?.unit.title, size: concept == .equal ? 27 : 21, tint: palette.fuel)
        return Group {
            if concept == .equal {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Температура ОЖ").font(.caption2)
                        temperature
                        CarPlaySparkline(points: activity.temperaturePoints, window: 300, minimumSpan: 18, tint: palette.tone(for: activity.level))
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Мгн. расход").font(.caption2)
                        consumption
                        CarPlaySparkline(points: activity.fuelPoints, window: 60, minimumSpan: 6, tint: palette.fuel)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Температура ОЖ").font(.caption2)
                    temperature
                    CarPlaySparkline(points: activity.temperaturePoints, window: 300, minimumSpan: 18, tint: palette.tone(for: activity.level))
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text("Мгн. расход").font(.caption2)
                        consumption
                    }
                }
            }
        }
        .padding(7)
        .accessibilityElement(children: .combine)
    }

    private var activity: CarPlayActivityState {
        let stale = scenario == .stale
        let expiresAt = time.addingTimeInterval(scenario == .fuelExpired ? -1 : 7)
        let fuel: CarPlayFuelReading? = scenario == .missing || stale ? nil
            : CarPlayFuelReading(value: scenario == .idle ? 0.8 : 7.4,
                                 unit: scenario == .idle ? .litresPerHour : .litresPer100km,
                                 observedAt: time.addingTimeInterval(-2), expiresAt: expiresAt)
        let cap: Double = scenario == .hot ? 117 : 92
        let temperaturePoints: [CarPlayChartPoint] = [
            .init(ageSeconds: 285, value: cap - 28, startsSegment: true),
            .init(ageSeconds: 260, value: cap - 23, startsSegment: false),
            .init(ageSeconds: 218, value: cap - 18, startsSegment: false),
            .init(ageSeconds: 187, value: cap - 13, startsSegment: false),
            .init(ageSeconds: 127, value: cap - 9, startsSegment: true),
            .init(ageSeconds: 95, value: cap - 8, startsSegment: false),
            .init(ageSeconds: 67, value: cap - 4, startsSegment: false),
            .init(ageSeconds: 37, value: cap - 2, startsSegment: false),
            .init(ageSeconds: 2, value: cap, startsSegment: false),
        ]
        let fuelValues: [Double] = scenario == .idle ? [0.7, 0.8, 0.6, 0.8, 0.8] : [5.8, 8.6, 6.2, 8.1, 7.4]
        let fuelPoints = zip([58, 45, 37, 14, 2], fuelValues).map { age, value in
            CarPlayChartPoint(ageSeconds: age, value: value, startsSegment: age == 58 || age == 14)
        }
        return .init(coolant: stale ? nil : Int(cap), sampleDate: time.addingTimeInterval(stale ? -40 : -2),
                     level: scenario == .hot ? .critical : .normal, fuel: fuel,
                     temperaturePoints: temperaturePoints, fuelPoints: fuelPoints,
                     diagnostics: scenario == .diagnosis ? .init(publication: 42, ble: "связь", obd: "свежие данные") : nil)
    }
}
#endif
