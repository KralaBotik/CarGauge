import CarGaugeCore
import Charts
import SwiftUI

private enum PeriodChoice: String, CaseIterable {
    case today = "Сегодня", week = "Неделя", month = "Месяц", year = "Год", all = "Всё время", custom = "Выбрать даты"
}

private enum OperatingMetric: String, CaseIterable {
    case distance = "Расстояние", engine = "Двигатель", fuel = "Топливо", consumption = "Расход"
    case idle = "Холостой ход", value = "Стоимость поездок", receipts = "Заправки"

    func amount(_ totals: OperatingTotals) -> Double? {
        switch self {
        case .distance: totals.distanceKm
        case .engine: totals.observedEngineSeconds > 0 ? totals.observedEngineSeconds / 3600 : nil
        case .fuel: totals.litres
        case .consumption: totals.averageLitresPer100km
        case .idle: totals.distanceSeconds > 0 ? totals.idleSeconds / 3600 : nil
        case .value: totals.tripCost
        case .receipts: totals.refuelCost
        }
    }

    func display(_ totals: OperatingTotals) -> String {
        guard let number = amount(totals) else { return "—" }
        switch self {
        case .distance: return InsightFormat.value(number, "км", digits: 2)
        case .engine, .idle: return InsightFormat.duration(number * 3600)
        case .fuel: return "≈ " + InsightFormat.volume(number)
        case .consumption: return "≈ " + InsightFormat.value(number, "л/100 км")
        case .value, .receipts: return InsightFormat.rubles(number, estimate: self == .value)
        }
    }
}

struct OperatingView: View {
    let archive: TelemetryArchive
    let isFixture: Bool
    @Environment(\.gaugePalette) private var palette
    @Environment(\.scenePhase) private var scenePhase
    @State private var period: OperatingPeriod = .month
    @State private var report: OperatingReport?
    @State private var message: String?
    @State private var showDates = false
    @State private var showPrice = false
    @State private var reload = UUID()

    private var title: String {
        switch period {
        case .today: "Сегодня"
        case .week: "Неделя"
        case .month: "Месяц"
        case .year: "Год"
        case .all: "Всё время"
        case .custom: "Свой период"
        }
    }

    var body: some View {
        GaugePage(spacing: 18) {
            HStack(spacing: 10) {
                Menu {
                    ForEach(PeriodChoice.allCases, id: \.self) { item in
                        Button(item.rawValue) { choose(item) }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(title).font(.headline)
                        Image(systemName: "chevron.down").font(.caption.bold())
                    }.frame(minHeight: 44)
                }
                .accessibilityIdentifier("stats-period")
                Spacer(minLength: 0)
                Button { showPrice = true } label: {
                    Label(priceTitle, systemImage: "fuelpump")
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("stats-price")
                .disabled(report == nil)
            }
            #if DEBUG
            if isFixture { SourceIndicator(source: .simulator) }
            #endif
            if let report {
                if report.current.clockChanges > 0 {
                    Text("Поездок с изменением системного времени исключено из расчёта — \(report.current.clockChanges).")
                        .font(.footnote).foregroundStyle(palette.warning)
                }
                if report.current.trips == 0 && report.current.refuels == 0 {
                    ContentUnavailableView("Нет записей", systemImage: "chart.bar",
                        description: Text("Выберите другой период или запишите поездку. Чеки можно добавить в настройках обслуживания."))
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("stats-empty")
                    if let prior = report.previous, prior.trips > 0 {
                        InsightRow("Поездок в прошлом периоде", String(prior.trips))
                    }
                } else {
                    OperatingChart(report: report).id(reload)
                    TotalsBreakdown(report: report)
                }
                if report.unassignedFills > 0 {
                    Text("Без точной даты или недоступны для чтения — \(report.unassignedFills). Чеки без даты учитываются только за всё время.")
                        .font(.footnote).foregroundStyle(palette.muted)
                }
            } else if let message {
                Text(message).foregroundStyle(palette.warning)
                Button("Повторить") { reload = UUID() }
            } else {
                ProgressView("Считаем итоги…").frame(maxWidth: .infinity, minHeight: 150)
            }
        }
        .task(id: reload) { await load(reload) }
        .onChange(of: scenePhase) { _, phase in if phase == .active { reload = UUID() } }
        .refreshable { await load(reload) }
        .sheet(isPresented: $showDates) {
            ReportDates(period: period) { report = nil; period = $0; reload = UUID() }
        }
        .sheet(isPresented: $showPrice, onDismiss: { reload = UUID() }) {
            if let report { PriceHistory(archive: archive, prices: report.prices, testData: isFixture) }
        }
    }

    private var priceTitle: String {
        guard let current = report?.prices.first(where: { $0.effective <= .now }) else { return "Цена литра" }
        return InsightFormat.value(current.rubles, "₽/л", digits: 2)
    }

    private func choose(_ item: PeriodChoice) {
        switch item {
        case .today: period = .today
        case .week: period = .week
        case .month: period = .month
        case .year: period = .year
        case .all: period = .all
        case .custom: showDates = true; return
        }
        report = nil
        reload = UUID()
    }

    private func load(_ ticket: UUID) async {
        message = nil
        do {
            let data = try await archive.operatingReport(period: period)
            guard !Task.isCancelled, ticket == reload else { return }
            report = data
        } catch {
            guard !Task.isCancelled, ticket == reload else { return }
            report = nil
            message = "Не удалось прочитать историю. \(error.localizedDescription)"
        }
    }
}

private struct OperatingChart: View {
    let report: OperatingReport
    @Environment(\.gaugePalette) private var palette
    @State private var metric = OperatingMetric.distance
    @State private var selection: Date?

    private var active: OperatingBucket? {
        guard let selection else { return nil }
        let start = Calendar.current.dateInterval(of: report.granularity, for: selection)?.start
        return report.series.first { $0.date == start && metric.amount($0.totals) != nil }
    }

    private func label(_ date: Date) -> String {
        let base = Date.FormatStyle(date: .omitted, time: .omitted).locale(InsightFormat.locale)
        switch report.granularity {
        case .hour: return date.formatted(base.hour().minute())
        case .month: return date.formatted(base.month(.abbreviated).year())
        case .year: return date.formatted(base.year())
        default: return date.formatted(base.day().month(.abbreviated))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Menu {
                    Picker("Показатель", selection: $metric) {
                        ForEach(OperatingMetric.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(metric.rawValue + (metric == .idle || metric == .engine ? ", ч" : ""))
                        Image(systemName: "chevron.down").font(.caption)
                    }.frame(minHeight: 44)
                }
                .accessibilityIdentifier("stats-metric")
                Spacer()
                if active != nil {
                    Button("Весь период") { selection = nil }.font(.subheadline).frame(minHeight: 44)
                }
            }
            Text(metric.display(active?.totals ?? report.current))
                .font(.system(size: 42, weight: .semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.52)
                .contentTransition(.numericText())
                .accessibilityIdentifier("stats-value")
            Text(active.map { label($0.date) } ?? InsightFormat.range(report.range))
                .font(.subheadline).foregroundStyle(palette.muted)
            if let previous = report.previous, active == nil, metric.amount(previous) != nil {
                Text("Ранее за сходный период · \(metric.display(previous))").font(.footnote)
                    .foregroundStyle(palette.muted)
            }

            if report.series.contains(where: { metric.amount($0.totals) != nil }) {
                bars
                Text("Коснитесь столбца для подробностей. Пустые интервалы не заполнены.")
                    .font(.caption).foregroundStyle(palette.muted)
            } else {
                Text("Для этого показателя нет данных.").font(.subheadline).foregroundStyle(palette.muted)
            }
        }
        .onChange(of: metric) { _, _ in selection = nil }
        .animation(.easeOut(duration: 0.18), value: metric)
    }

    private var bars: some View {
        let chosen = active?.date
        return Chart(report.series) { bucket in
            if let value = metric.amount(bucket.totals) {
                BarMark(x: .value("Период", bucket.date, unit: report.granularity),
                        y: .value(metric.rawValue, value))
                    .cornerRadius(3)
                    .foregroundStyle(palette.accent.opacity(chosen == nil || chosen == bucket.date ? 1 : 0.35))
                    .accessibilityLabel(Text(label(bucket.date)))
                    .accessibilityValue(Text(metric.display(bucket.totals)))
            }
        }
        .chartXSelection(value: $selection)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { mark in
                if let date = mark.as(Date.self) { AxisValueLabel { Text(label(date)) } }
            }
        }
        .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) }
        .frame(height: 154)
        .accessibilityIdentifier("stats-bars")
    }
}

private struct TotalsBreakdown: View {
    let report: OperatingReport
    @Environment(\.gaugePalette) private var palette
    private var t: OperatingTotals { report.current }
    private func time(_ seconds: Double, has: Bool) -> String { InsightFormat.duration(has ? seconds : nil) }

    var body: some View {
        GaugeSection(title: "В пути", headerID: "stats-summary") {
            InsightRow("Поездок", String(t.trips))
            InsightRow("Расстояние", InsightFormat.value(t.distanceKm, "км", digits: 2))
            InsightRow("Двигатель работал", time(t.observedEngineSeconds, has: t.observedEngineSeconds > 0))
            InsightRow("В движении", time(t.movingSeconds, has: t.distanceSeconds > 0))
            InsightRow("Холостой ход", time(t.idleSeconds, has: t.distanceSeconds > 0))
            if t.transitionSeconds > 0 {
                InsightRow("Трогание и остановка", driveDuration(t.transitionSeconds))
            }
            InsightRow("Доля холостого хода", InsightFormat.value(t.idleFraction.map { $0 * 100 }, "%", digits: 0))
            InsightRow("Средняя с остановками", InsightFormat.value(t.meanSpeed, "км/ч"))
            InsightRow("Максимальная скорость", InsightFormat.value(t.peakSpeed, "км/ч"))
        }
        GaugeSection(title: "По показаниям автомобиля") {
            Text("Оценка только за время с данными. Прогрев до подключения и пропуски не добавлены.")
                .font(.footnote).foregroundStyle(palette.muted)
            InsightRow("Потрачено топлива", InsightFormat.volume(t.litres))
            InsightRow("На холостом ходу", InsightFormat.volume(t.idleLitres))
            InsightRow("Средний расход", InsightFormat.value(t.averageLitresPer100km, "л/100 км"))
            InsightRow("Топливо в поездках", InsightFormat.rubles(t.tripCost))
            InsightRow("Из него на холостом ходу", InsightFormat.rubles(t.idleCost))
            InsightRow("Топливо на километр", InsightFormat.rubles(t.costPerKm))
            if t.elapsedSeconds > 0 {
                Text("Расход оценён за \(driveDuration(t.fuelSeconds)) из \(driveDuration(t.elapsedSeconds)) записи.")
                    .font(.footnote).foregroundStyle(palette.muted)
                if t.pricedSeconds + 0.001 < t.fuelSeconds {
                    Text("Цена известна за \(driveDuration(t.pricedSeconds)). Укажите цену на дату поездки через кнопку вверху.")
                        .font(.footnote).foregroundStyle(palette.warning)
                }
            }
            DisclosureGroup("Полнота данных") {
                VStack(spacing: 10) {
                    InsightRow("Время со скоростью", driveDuration(t.distanceSeconds))
                    InsightRow("Скорость и расход вместе", driveDuration(t.pairedSeconds))
                    InsightRow("Расход на холостом ходу", driveDuration(t.idleFuelSeconds))
                    InsightRow("Стоимость километра", driveDuration(t.pricedPairedSeconds))
                    InsightRow("Подключились после запуска", String(t.lateStarts))
                    InsightRow("Пропуски", String(t.gaps))
                }.padding(.top, 8)
                Text("После разрыва связь может восстановиться с новой записью поездки. Поездка, пересекающая полночь, может попасть в два дня. Средний расход и стоимость километра считаются только по совпадающим интервалам. Оценка Speed Density зависит от полноты записи и калибровки.")
                    .font(.footnote).foregroundStyle(palette.muted)
            }
        }
        GaugeSection(title: "Чеки заправок") {
            InsightRow("Заправок", String(t.refuels))
            InsightRow("Куплено", InsightFormat.volume(t.purchasedLitres))
            InsightRow("Оплачено по записям", InsightFormat.rubles(t.refuelCost, estimate: false))
            if t.unknownRefuelCosts > 0 { InsightRow("Без суммы", String(t.unknownRefuelCosts)) }
            Text("Покупки из журнала обслуживания. Их не складываем со стоимостью поездок.")
                .font(.footnote).foregroundStyle(palette.muted)
        }
        if let prior = report.previous {
            GaugeSection(title: "Предыдущий период") {
                Text(InsightFormat.range(report.previousRange)).font(.footnote).foregroundStyle(palette.muted)
                InsightRow("Поездок", String(prior.trips))
                InsightRow("Покрытие расхода", InsightFormat.value(prior.fuelCoverage.map { $0 * 100 }, "%"))
                InsightRow("Сейчас", InsightFormat.value(t.fuelCoverage.map { $0 * 100 }, "%"))
                ForEach(OperatingMetric.allCases, id: \.self) { metric in
                    InsightRow(metric.rawValue, metric.display(prior))
                }
            }
        }
    }
}

private struct ReportDates: View {
    let period: OperatingPeriod
    let apply: (OperatingPeriod) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var from = Calendar.current.date(byAdding: .day, value: -29, to: .now) ?? .now
    @State private var through = Date()
    var body: some View {
        NavigationStack {
            Form {
                DatePicker("С", selection: $from, in: ...Date.now, displayedComponents: .date)
                DatePicker("По", selection: $through, in: ...Date.now, displayedComponents: .date)
                if from > through && !Calendar.current.isDate(from, inSameDayAs: through) {
                    Text("Дата начала позже окончания.").foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Период").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Применить") { apply(.custom(from, through)); dismiss() }
                        .accessibilityIdentifier("period-apply")
                        .disabled(Calendar.current.startOfDay(for: from) > through)
                }
            }
            .onAppear {
                if case .custom(let a, let b) = period { from = a; through = b }
            }
        }.presentationDetents([.medium, .large])
    }
}
