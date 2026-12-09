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
            if isSmall {
                GeometryReader { geometry in
                    withEvaluationDate { date in smallContent(at: date, size: geometry.size) }
                        .frame(width: geometry.size.width, height: geometry.size.height, alignment: .leading)
                }
            } else {
                withEvaluationDate { date in content(at: date) }
            }
        }
        .padding(.horizontal, isSmall ? 7 : 12)
        .padding(.vertical, isSmall ? 5 : 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func withEvaluationDate<Content: View>(@ViewBuilder make: @escaping (Date) -> Content) -> some View {
        if let evaluationDate {
            make(evaluationDate)
        } else {
            TimelineView(.explicit(state.redrawDates(from: .now))) { context in make(context.date) }
        }
    }

    private func smallContent(at date: Date, size: CGSize) -> some View {
        let temperature = state.temperature(at: date, systemIsStale: isStale)
        let fuel = state.currentFuel(at: date, systemIsStale: isStale)
        let noData = temperature == nil && fuel == nil
        let alert = temperature.flatMap { _ in state.level.glanceTitle }
        let diagnostic = state.diagnostics != nil
        let test = source == .simulator
        let narrow = size.width < 190
        let tall = size.height >= 84
        let showCharts = !narrow && !diagnostic && size.height >= (alert != nil || test ? 84 : 64)
        let chartReadingHeight: CGFloat? = showCharts ? (tall ? 42 : 36) : nil
        let temperatureWidth = max(0, (size.width - 15) * 0.46)
        let fuelWidth = max(0, size.width - 15 - temperatureWidth)
        let temperatureTint = temperature == nil ? palette.reading.opacity(0.82) : palette.tone(for: state.level)
        let fuelTint = fuel == nil ? palette.reading.opacity(0.82) : palette.fuel
        let temperatureTitle = narrow ? "Темп. ОЖ" : "Температура ОЖ"

        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .top, spacing: 7) {
                VStack(alignment: .leading, spacing: 1) {
                    if diagnostic, let alert {
                        smallTitle(alert, accessibility: "Температура ОЖ, \(alert)", tint: temperatureTint)
                    } else {
                        smallTitle(temperatureTitle, accessibility: "Температура ОЖ")
                    }
                    SmallMetric(value: temperature.map(String.init) ?? "—", unit: "°C",
                                size: diagnostic ? 22 : narrow ? 28 : tall ? 35 : 30, tint: temperatureTint)
                        .frame(height: chartReadingHeight, alignment: .bottomLeading)
                    if showCharts, temperature != nil, !state.temperaturePoints.isEmpty {
                        CarPlaySparkline(points: state.temperaturePoints, window: Int(CarPlayActivityState.temperatureWindow),
                                          minimumSpan: 18, tint: temperatureTint, height: tall ? 13 : 10,
                                          accessibilityTitle: "График температуры")
                    }
                }
                .frame(width: temperatureWidth, alignment: .leading)
                Rectangle().fill(Color.primary.opacity(0.14))
                    .frame(width: 1, height: diagnostic ? 24 : 34)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    smallTitle("Мгн. расход", accessibility: "Мгновенный расход")
                    SmallMetric(value: fuel.map { $0.approximation(locale: locale) } ?? "—", unit: fuel?.unit.title,
                                size: diagnostic ? 19 : narrow ? 22 : tall ? 27 : 24, tint: fuelTint,
                                stacksUnit: narrow && !diagnostic && fuel?.unit == .litresPer100km)
                        .frame(height: chartReadingHeight, alignment: .bottomLeading)
                    if showCharts, let fuel, !state.fuelPoints.isEmpty {
                        CarPlaySparkline(points: state.fuelPoints, window: Int(CarPlayActivityState.fuelWindow),
                                          minimumSpan: fuel.unit == .litresPerHour ? 1.5 : 6, tint: fuelTint,
                                          height: tall ? 13 : 10, accessibilityTitle: "График расхода")
                    }
                }
                .frame(width: fuelWidth, alignment: .leading)
            }
            if !diagnostic, noData || alert != nil || test {
                let status = noData ? "Нет свежих данных" : alert ?? ""
                Text([status, test ? "Тестовые данные" : ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(alert == nil ? palette.reading.opacity(0.82) : temperatureTint)
            }
            if let diagnostics = state.diagnostics {
                smallDiagnostics(diagnostics, noData: noData, test: test,
                                 temperatureWidth: temperatureWidth, fuelWidth: fuelWidth)
            }
        }
    }

    private func smallTitle(_ title: String, accessibility: String, tint: Color? = nil) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(tint ?? palette.reading.opacity(0.82))
            .lineLimit(1)
            .minimumScaleFactor(0.65)
            .accessibilityLabel(accessibility)
    }

    private func smallDiagnostics(_ value: CarPlayActivityDiagnostics, noData: Bool, test: Bool,
                                  temperatureWidth: CGFloat, fuelWidth: CGFloat) -> some View {
        let moment = state.sampleDate.map { $0.formatted(.dateTime.hour().minute().second().locale(locale)) } ?? "—"
        let observation = "Замер ОЖ \(moment) · #\(value.publication)" + (test ? " · Тестовые данные" : "")
        return VStack(alignment: .leading, spacing: 1) {
            Text(observation)
            HStack(spacing: 15) {
                Text("BLE: \(value.ble)").frame(width: temperatureWidth, alignment: .leading)
                Text("OBD: \(noData ? "нет данных" : value.obd)")
                    .accessibilityLabel(noData ? "OBD: Нет свежих данных" : "OBD: \(value.obd)")
                    .frame(width: fuelWidth, alignment: .leading)
            }
        }
        .font(.system(size: 10))
        .monospacedDigit()
        .foregroundStyle(palette.reading.opacity(0.82))
        .lineLimit(1)
        .minimumScaleFactor(0.65)
    }

    private func content(at now: Date) -> some View {
        let temperature = state.temperature(at: now, systemIsStale: isStale)
        let fuel = state.currentFuel(at: now, systemIsStale: isStale)
        return ViewThatFits {
            card(temperature: temperature, fuel: fuel) {
                if state.diagnostics == nil {
                    columns(temperature: temperature, fuel: fuel, charts: true)
                        .frame(minWidth: 222)
                } else {
                    compactMetrics(temperature: temperature, fuel: fuel)
                }
            }
            card(temperature: temperature, fuel: fuel) {
                compactMetrics(temperature: temperature, fuel: fuel, tight: state.diagnostics != nil)
            }
            card(temperature: temperature, fuel: fuel, tight: true) {
                compactMetrics(temperature: temperature, fuel: fuel, tight: true)
            }
        }
    }

    private func card<Values: View>(temperature: Int?, fuel: CarPlayFuelReading?, tight: Bool = false,
                                   @ViewBuilder values: () -> Values) -> some View {
        VStack(alignment: .leading, spacing: tight ? 2 : 4) {
            values()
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
                diagnosticRow(diagnostics, hasFreshData: temperature != nil || fuel != nil, tight: tight)
            }
            if source == .simulator { testBadge.foregroundStyle(.secondary) }
        }
    }

    private func compactMetrics(temperature: Int?, fuel: CarPlayFuelReading?, tight: Bool = false) -> some View {
        ViewThatFits {
            columns(temperature: temperature, fuel: fuel, charts: false, tight: tight)
                .frame(minWidth: 136)
            VStack(alignment: .leading, spacing: 5) {
                temperatureColumn(temperature, compact: true, charts: false, tight: tight)
                fuelColumn(fuel, compact: true, charts: false, tight: tight)
            }
        }
    }

    private func columns(temperature: Int?, fuel: CarPlayFuelReading?, charts: Bool, tight: Bool = false) -> some View {
        HStack(alignment: .top, spacing: charts ? 10 : 4) {
            temperatureColumn(temperature, compact: !charts, charts: charts, tight: tight)
                .frame(idealWidth: charts ? 115 : nil, maxWidth: charts ? .infinity : nil, alignment: .leading)
                .frame(width: charts ? nil : 61, alignment: .leading)
            Rectangle()
                .fill(Color.primary.opacity(0.14))
                .frame(width: 1, height: charts ? 31 : 25)
                .padding(.top, 4)
                .accessibilityHidden(true)
            fuelColumn(fuel, compact: !charts, charts: charts, tight: tight)
                .frame(idealWidth: charts ? 104 : nil, maxWidth: charts ? .infinity : nil, alignment: .leading)
                .frame(width: charts ? nil : 66, alignment: .leading)
        }
    }

    private func temperatureColumn(_ value: Int?, compact: Bool, charts: Bool, tight: Bool) -> some View {
        let tint = value == nil ? Color.secondary : palette.tone(for: state.level)
        let size: CGFloat = tight ? 0.58 : compact ? 0.69 : isSmall ? 0.8 : 1
        return VStack(alignment: .leading, spacing: isSmall ? 1 : 3) {
            Text(compact ? "Темп. ОЖ" : "Температура ОЖ")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.66)
                .accessibilityLabel("Температура ОЖ")
            CarPlayMetric(value: value.map(String.init) ?? "—", unit: "°C",
                          size: temperatureSize * size, tint: tint)
            if charts, value != nil, !state.temperaturePoints.isEmpty {
                CarPlaySparkline(points: state.temperaturePoints, window: Int(CarPlayActivityState.temperatureWindow),
                                  minimumSpan: 18, tint: tint, height: isSmall ? 11 : 15)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func fuelColumn(_ reading: CarPlayFuelReading?, compact: Bool, charts: Bool, tight: Bool) -> some View {
        let tint = reading == nil ? Color.secondary : palette.fuel
        let size: CGFloat = tight ? 0.57 : compact ? 0.68 : isSmall ? 0.8 : 1
        return VStack(alignment: .leading, spacing: isSmall ? 1 : 3) {
            Text("Мгн. расход")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.66)
                .accessibilityLabel("Мгновенный расход")
            CarPlayMetric(value: reading.map { $0.approximation(locale: locale) } ?? "—",
                          unit: reading?.unit.title, size: fuelSize * size, tint: tint)
            if charts, let reading, !state.fuelPoints.isEmpty {
                CarPlaySparkline(points: state.fuelPoints, window: Int(CarPlayActivityState.fuelWindow),
                                  minimumSpan: reading.unit == .litresPerHour ? 1.5 : 6,
                                  tint: tint, height: isSmall ? 11 : 15)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func diagnosticRow(_ value: CarPlayActivityDiagnostics, hasFreshData: Bool, tight: Bool) -> some View {
        let moment = state.sampleDate.map { $0.formatted(.dateTime.hour().minute().second().locale(locale)) } ?? "—"
        let transport = "BLE: \(value.ble)"
        let response = "OBD: \(hasFreshData ? value.obd : "нет данных")"
        return VStack(alignment: .leading, spacing: 1) {
            Text("Замер ОЖ \(moment) · #\(value.publication)")
            if tight {
                Text("\(transport) · \(response)")
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            } else {
                ViewThatFits(in: .horizontal) {
                    Text("\(transport) · \(response)").fixedSize()
                    VStack(alignment: .leading, spacing: 1) {
                        Text(transport)
                        Text(response)
                    }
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

private struct SmallMetric: View {
    let value: String
    let unit: String?
    let size: CGFloat
    let tint: Color
    var stacksUnit = false

    var body: some View {
        Group {
            if stacksUnit {
                VStack(alignment: .leading, spacing: 0) {
                    digits
                    units
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    digits
                    units
                }
            }
        }
        .foregroundStyle(tint)
    }

    private var digits: some View {
        Text(value)
            .font(.system(size: size, weight: .semibold))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.5)
    }

    @ViewBuilder private var units: some View {
        if let unit {
            Text(unit)
                .font(.system(size: 10, weight: .medium))
                .fixedSize()
        }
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
    var height: CGFloat = 15
    var accessibilityTitle: String? = nil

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
        .frame(height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityTitle ?? "")
        .accessibilityHidden(accessibilityTitle == nil)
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
                Text("Тестовые данные · \(concept.title) · \(scenario.title)")
                    .font(.caption.weight(.semibold))
                    .accessibilityIdentifier("carplay-fixture-selection")
                selector("Варианты", items: Concept.allCases, selected: concept, title: \.title, group: "concept") { concept = $0 }
                selector("Сценарии", items: Scenario.allCases, selected: scenario, title: \.title, group: "state") { scenario = $0 }
                fixtureCard(width: 240, height: 78, palette: palette)
                    .accessibilityIdentifier("carplay-card-wide")
                fixtureCard(width: 170, height: 78, palette: palette)
                    .accessibilityIdentifier("carplay-card-narrow")
                fixtureCard(width: 240, height: 100, palette: palette)
                    .accessibilityIdentifier("carplay-card-tall")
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
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 3), spacing: 4) {
                ForEach(items, id: \.self) { item in
                    Button { select(item) } label: {
                        Text(item[keyPath: title])
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)
                    .tint(item == selected ? .accentColor : .secondary)
                    .accessibilityAddTraits(item == selected ? .isSelected : [])
                    .accessibilityIdentifier("carplay-\(group)-\(item.rawValue)")
                }
            }
        }
    }

    private func fixtureCard(width: CGFloat, height: CGFloat, palette: InstrumentPalette) -> some View {
        Group {
            if concept == .priority {
                GlanceActivityInstrument(state: activity, source: .vehicle, isStale: scenario == .stale,
                                         isSmall: true, evaluationDate: time)
            } else {
                alternativeFace(palette, showCharts: width >= 240)
            }
        }
        .frame(width: width, height: height, alignment: .leading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 16))
    }

    private func alternativeFace(_ palette: InstrumentPalette, showCharts: Bool) -> some View {
        let coolant = activity.temperature(at: time, systemIsStale: scenario == .stale)
        let fuel = activity.currentFuel(at: time, systemIsStale: scenario == .stale)
        let temperature = CarPlayMetric(value: coolant.map(String.init) ?? "—", unit: "°C",
                                        size: 26, tint: palette.tone(for: activity.level))
        let consumption = CarPlayMetric(value: fuel.map { $0.approximation(locale: Locale(identifier: "ru_RU")) } ?? "—",
                                        unit: fuel?.unit.title, size: concept == .equal ? 26 : 17, tint: palette.fuel)
        return Group {
            if concept == .equal {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Температура ОЖ").font(.caption2)
                        temperature
                        if showCharts {
                            CarPlaySparkline(points: activity.temperaturePoints, window: 300, minimumSpan: 18,
                                              tint: palette.tone(for: activity.level), height: 9)
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Мгн. расход").font(.caption2)
                        consumption
                        if showCharts {
                            CarPlaySparkline(points: activity.fuelPoints, window: 60, minimumSpan: 6, tint: palette.fuel, height: 9)
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("Температура ОЖ").font(.caption2)
                        temperature
                    }
                    if showCharts {
                        CarPlaySparkline(points: activity.temperaturePoints, window: 300, minimumSpan: 18,
                                          tint: palette.tone(for: activity.level), height: 9)
                    }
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
