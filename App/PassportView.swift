import CarGaugeCore
import Charts
import SwiftUI

struct PassportView: View {
    let drive: DriveMonitor
    let showDiagnostics: () -> Void
    @Environment(\.gaugePalette) private var palette
    @Environment(\.scenePhase) private var scenePhase
    @State private var result: PassportReport?
    @State private var message: String?
    @State private var selected: PassportSeries?
    @State private var updated = Date()
    @State private var reload = UUID()

    var body: some View {
        GaugePage(spacing: GaugeSpacing.large) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Hyundai Elantra HD").font(.title2.bold())
                    Text("2011 · G4FC 1.6 · МКПП").font(.subheadline).foregroundStyle(palette.muted)
                }
                Spacer()
                Button { reload = UUID() } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                }.accessibilityLabel("Обновить паспорт")
            }
            #if DEBUG
            if drive.isFixture { SourceIndicator(source: .simulator) }
            #endif
            PassportDiagnosis(health: drive.health, codes: result?.activeCodes ?? [], open: showDiagnostics)
            if let message {
                Text(message).foregroundStyle(palette.warning)
            } else if let result {
                content(result)
            } else {
                ProgressView("Сравниваем поездки…").frame(maxWidth: .infinity, minHeight: 140)
            }
        }
        .task(id: reload) { await load(reload) }
        .onChange(of: scenePhase) { _, phase in if phase == .active { reload = UUID() } }
        .refreshable { await load(reload) }
        .sheet(item: $selected) { item in
            PassportDetail(drive: drive, series: item, modes: result?.series.filter { $0.metric == item.metric } ?? [item],
                           now: updated)
        }
    }

    private func load(_ ticket: UUID) async {
        let start = Date()
        message = nil
        do {
            let report = try await drive.archive.passportReport(now: start)
            guard !Task.isCancelled, reload == ticket else { return }
            updated = start
            result = report
        } catch {
            if !Task.isCancelled && ticket == reload {
                result = nil
                message = "Не удалось сравнить поездки. " + error.localizedDescription
            }
        }
    }

    @ViewBuilder private func content(_ report: PassportReport) -> some View {
        let groups = Dictionary(grouping: report.series, by: \.metric)
        let changes = report.series.filter { $0.state == .deviation || $0.state == .recovered }
        if report.series.isEmpty {
            ContentUnavailableView("Изучаем автомобиль", systemImage: "waveform.path.ecg",
                description: Text("Здесь появятся сравнения поездок при близкой нагрузке и температуре. Для личного диапазона нужны хотя бы пять сопоставимых поездок."))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("passport-empty")
        } else {
            if !changes.isEmpty {
                GaugeSection(title: "Изменения", headerID: "passport-changes") {
                    ForEach(changes) { row($0, key: "passport-change") }
                }
            }
            GaugeSection(title: "Наблюдения") {
                Text("Завершённых поездок — \(report.tripCount). По состоянию на \(InsightFormat.date(updated, time: true)).")
                    .font(.footnote).foregroundStyle(palette.muted)
                if report.excludedTrips > 0 {
                    Text("Вне расчёта ориентира — \(report.excludedTrips). Причиной могут быть пропуски, ошибки или недостаток замеров.")
                        .font(.footnote).foregroundStyle(palette.muted)
                }
                ForEach(PassportMetric.allCases, id: \.self) { metric in
                    if let first = groups[metric]?.first {
                        row(first, key: "passport-metric")
                    }
                }
            }
        }
        let missing = PassportMetric.allCases.filter { groups[$0] == nil }
        if !missing.isEmpty {
            DisclosureGroup("Пока без сравнения · \(missing.count)") {
                ForEach(missing, id: \.self) { metric in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(metric.title).font(.subheadline.bold())
                        Text(metric.note).font(.footnote).foregroundStyle(palette.muted)
                    }.padding(.top, 10).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        Text("Для сравнения нужна зафиксированная остановка или новый запуск после обрыва. В фоне дополнительные замеры зависят от скорости адаптера. Личная история не подтверждает исправность. Для кодов ЭБУ и обследования откройте диагностику.")
            .font(.footnote).foregroundStyle(palette.muted)
    }

    private func row(_ series: PassportSeries, key: String) -> some View {
        Button { selected = series } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(series.metric.title).font(.headline)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(palette.muted)
                }
                Text(series.context).font(.caption).foregroundStyle(palette.muted)
                ViewThatFits(in: .horizontal) {
                    HStack {
                        status(series).fixedSize()
                        Spacer()
                        lastValue(series).fixedSize()
                    }
                    VStack(alignment: .leading) { status(series); lastValue(series) }
                }
                if let point = series.points.last(where: { !$0.excluded }) {
                    Text(InsightFormat.date(point.date)).font(.caption2).foregroundStyle(palette.muted)
                }
            }
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(key)
    }

    private func status(_ series: PassportSeries) -> some View {
        Text(series.state.title).font(.subheadline.weight(.medium))
            .foregroundStyle(series.state.tone(palette))
    }

    private func lastValue(_ series: PassportSeries) -> some View {
        Text(series.metric.display(series.points.last(where: { !$0.excluded })?.value))
            .monospacedDigit().font(.subheadline.bold())
    }
}

private struct PassportDiagnosis: View {
    @ObservedObject var health: VehicleHealthMonitor
    let codes: [String]
    let open: () -> Void
    @Environment(\.gaugePalette) private var palette
    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("Диагностика", systemImage: "waveform.path.ecg").font(.headline)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.bold())
                }
                if let issue = health.openIssues.first(where: { $0.severity == .critical }) ?? health.openIssues.first {
                    Text(health.rules.first(where: { $0.id == issue.ruleID })?.title ?? "Открытое событие")
                        .foregroundStyle(issue.severity == .critical ? palette.critical : palette.warning)
                }
                if !codes.isEmpty {
                    Text("Коды без отметки об исчезновении · " + codes.prefix(5).joined(separator: ", "))
                        .font(.subheadline).foregroundStyle(palette.warning)
                } else {
                    Text("Проверки, коды ЭБУ и журнал событий").font(.footnote).foregroundStyle(palette.muted)
                }
            }
            .multilineTextAlignment(.leading)
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
        }
        .accessibilityIdentifier("passport-diagnostics")
    }
}

private extension PassportMetric {
    func display(_ value: Double?) -> String { InsightFormat.value(value, unit, digits: digits) }
}

private extension PassportState {
    func tone(_ palette: GaugePalette) -> Color {
        switch self {
        case .deviation: palette.warning
        case .recovered: palette.operating
        case .inactive, .learning: palette.muted
        case .reference: palette.accent
        case .watch: palette.warming
        }
    }
}

private struct PassportDetail: View {
    let drive: DriveMonitor
    @State var series: PassportSeries
    let modes: [PassportSeries]
    let now: Date
    @Environment(\.dismiss) private var dismiss
    @Environment(\.gaugePalette) private var palette
    @State private var days = 30
    @State private var cursor: Date?
    @State private var trip: RecordedTrip?
    @State private var message: String?
    @State private var historyCount = 10

    private var metric: PassportMetric { series.metric }
    private var start: Date { now - Double(days) * 86_400 }
    private var points: [PassportPoint] { series.points.filter { $0.date > start && $0.date <= now } }
    private var selection: PassportPoint? {
        guard let cursor else { return points.last(where: { !$0.excluded }) ?? points.last }
        return points.min { abs($0.date.timeIntervalSince(cursor)) < abs($1.date.timeIntervalSince(cursor)) }
    }

    var body: some View {
        NavigationStack {
            GaugePage(spacing: 16) {
                #if DEBUG
                if drive.isFixture { SourceIndicator(source: .simulator) }
                #endif
                Text(metric.title).font(.title2.bold()).accessibilityIdentifier("passport-detail")
                if modes.count > 1 {
                    Menu {
                        ForEach(modes) { mode in
                            Button(mode.context) { series = mode; cursor = nil; historyCount = 10 }
                        }
                    } label: {
                        Label(series.context, systemImage: "slider.horizontal.3")
                            .font(.subheadline).multilineTextAlignment(.leading).frame(minHeight: 44)
                    }
                } else {
                    Text(series.context).font(.subheadline).foregroundStyle(palette.muted)
                }
                Text(series.state.title).font(.headline).foregroundStyle(series.state.tone(palette))
                Text(series.explanation).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                if let low = series.lower, let high = series.upper {
                    InsightRow("Личный диапазон", metric.display(low) + " – " + metric.display(high))
                }
                Picker("Период", selection: $days) {
                    ForEach([7, 30, 90], id: \.self) { Text("\($0) дней").tag($0) }
                }.pickerStyle(.segmented).onChange(of: days) { _, _ in cursor = nil }
                if points.isEmpty {
                    Text("В этом периоде нет сопоставимых замеров.").foregroundStyle(palette.muted)
                } else {
                    plot
                    if let selection { tripButton(selection) }
                }
                comparisons
                GaugeSection(title: "Как проверить") {
                    if !series.related.isEmpty {
                        Text("В тех же поездках менялись и другие показатели — " + series.related.joined(separator: ", ") + ". Совпадение не доказывает общую причину.")
                    }
                    Text(series.recommendation)
                }.font(.subheadline)
                GaugeSection(title: "По поездкам") {
                    ForEach(Array(series.points.suffix(historyCount).reversed())) { tripButton($0) }
                    if series.points.count > historyCount { Button("Раньше") { historyCount += 20 } }
                }
                if let message { Text(message).font(.footnote).foregroundStyle(palette.warning) }
            }
            .navigationTitle("Сравнение").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }.accessibilityIdentifier("passport-close")
                }
            }
            .sheet(item: $trip) { DriveTripDetail(drive: drive, trip: $0) }
        }
    }

    private var plot: some View {
        let chosen = selection?.id
        return Chart {
            if let low = series.lower, let high = series.upper {
                RectangleMark(xStart: .value("С", start), xEnd: .value("По", now),
                              yStart: .value("Нижняя граница", low), yEnd: .value("Верхняя граница", high))
                    .foregroundStyle(palette.accent.opacity(0.13))
            }
            ForEach(points) { point in
                PointMark(x: .value("Поездка", point.date), y: .value(metric.title, point.value))
                    .foregroundStyle(point.excluded ? palette.muted : point.state.tone(palette))
                    .symbolSize(point.id == chosen ? 96 : 32)
                    .accessibilityLabel(Text(InsightFormat.date(point.date)))
                    .accessibilityValue(Text(metric.display(point.value)))
            }
            if let selection {
                RuleMark(x: .value("Выбрано", selection.date)).foregroundStyle(palette.muted.opacity(0.5))
            }
        }
        .chartXScale(domain: start...now, range: .plotDimension(startPadding: 6, endPadding: 18))
        .chartYScale(domain: .automatic(includesZero: false))
        .chartXSelection(value: $cursor)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { mark in
                if let date = mark.as(Date.self) {
                    AxisValueLabel { Text(date.formatted(.dateTime.day().month(.abbreviated).locale(InsightFormat.locale))) }
                }
            }
        }
        .frame(height: 154)
        .accessibilityIdentifier("passport-plot")
    }

    private func tripCount(_ count: Int) -> String {
        if (11...14).contains(count % 100) { return "\(count) поездок" }
        switch count % 10 {
        case 1: return "\(count) поездка"
        case 2...4: return "\(count) поездки"
        default: return "\(count) поездок"
        }
    }

    private var comparisons: some View {
        GaugeSection(title: "Медиана по поездкам") {
            ForEach(series.trends) { trend in
                VStack(alignment: .leading, spacing: 4) {
                    InsightRow("За \(trend.id) дней · \(tripCount(trend.count))", metric.display(trend.current))
                    Text("Предыдущие \(trend.id) дней · \(metric.display(trend.previous)) · \(tripCount(trend.previousCount))")
                        .font(.caption).foregroundStyle(palette.muted)
                }
            }
            Text("Точка — одна поездка в выбранном режиме. Затенённая полоса показывает личный диапазон. Пропущенные измерения не соединяются.")
                .font(.footnote).foregroundStyle(palette.muted)
        }
    }

    private func tripButton(_ point: PassportPoint) -> some View {
        Button {
            Task {
                do {
                    trip = try await drive.archive.trip(id: point.id)
                    if trip == nil { message = "Поездка недоступна." }
                } catch { message = error.localizedDescription }
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                InsightRow(InsightFormat.date(point.date, time: true), metric.display(point.value))
                Text(point.excluded ? "Вне сравнения" : "\(point.state.title) · замеров \(point.count)")
                    .font(.caption).foregroundStyle(palette.muted)
            }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }.accessibilityIdentifier("passport-trip")
    }
}
