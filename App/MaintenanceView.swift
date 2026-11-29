import CarGaugeCore
import SwiftUI

@MainActor
struct MaintenanceView: View {
    let store: any MaintenanceStore
    var compareRecord: ((MaintenanceRecord, MaintenanceComponent) -> Void)? = nil
    @ObservedObject var portal: VehicleServicePortal

    @Environment(\.gaugePalette) private var palette
    @State private var ledger = MaintenanceLedger()
    @State private var counters = MaintenanceCounters()
    @State private var page = Page.overview
    @State private var presentation: EditorPresentation?

    private var editor: Editor? {
        get { presentation?.editor }
        nonmutating set {
            presentation = newValue.map {
                .init(editor: $0, components: ledger.components, recent: recentComponents,
                      suggested: ledger.latestOdometer, settings: ledger.settings)
            }
        }
    }

    private var recentComponents: [String] {
        var seen = Set<String>()
        return Array(ledger.records.sorted { $0.displayDate > $1.displayDate }.lazy
            .flatMap(\.work).map(\.componentID).filter { seen.insert($0).inserted }.prefix(5))
    }

    private struct EditorPresentation: Identifiable {
        let id = UUID()
        let editor: Editor
        let components: [MaintenanceComponent]
        let recent: [String]
        let suggested: MaintenanceOdometer?
        let settings: MaintenanceSettings
    }
    @State private var pendingDelete: Deletion?
    @State private var confirmsDeletion = false
    @State private var error: String?
    @State private var loaded = false

    enum Page: String, CaseIterable, Identifiable {
        case overview, journal, fills, catalog, expenses
        var id: Self { self }
        var title: String {
            switch self {
            case .overview: "Сводка"
            case .journal: "Журнал"
            case .fills: "Заправки"
            case .catalog: "Каталог"
            case .expenses: "Расходы"
            }
        }
    }

    private enum Editor {
        case record(MaintenanceRecord?), odometer(MaintenanceOdometer?), fill(MaintenanceFill?)
        case rule(MaintenanceRule?, String?), component, settings
    }

    private enum Deletion {
        case record(UUID), odometer(UUID), fill(UUID), rule(UUID)
        var change: MaintenanceChange {
            switch self {
            case .record(let id): .deleteRecord(id)
            case .odometer(let id): .deleteOdometer(id)
            case .fill(let id): .deleteFill(id)
            case .rule(let id): .deleteRule(id)
            }
        }
    }

    var body: some View {
        GaugePage(spacing: GaugeSpacing.section) {
            if let unavailable = ledger.unavailableRows, !unavailable.isEmpty {
                Text("Часть записей недоступна (\(unavailable.count)). Их оригиналы входят в резервную копию.")
                    .font(.footnote).foregroundStyle(palette.warning)
            }
            if page != .overview { Button("В гараж") { page = .overview }.buttonStyle(GaugeActionStyle()) }
            if let error {
                Text(error).font(.footnote).foregroundStyle(palette.warning)
                Button("Перечитать журнал") { Task { await reload() } }.buttonStyle(GaugeActionStyle())
            }
            if loaded {
                switch page {
                case .overview: overview
                case .journal: journal
                case .fills: fuel
                case .catalog: catalog
                case .expenses: expenses
                }
            } else if error == nil {
                ProgressView("Загрузка журнала")
            }
        }
        .id(page)
        .accessibilityIdentifier("maintenance-screen")
        .task { await reload() }
        .sheet(item: $presentation) { item in
            switch item.editor {
            case .record(let record):
                MaintenanceRecordEditor(record: record, components: item.components, recent: item.recent, suggested: item.suggested, commit: commit)
            case .odometer(let reading):
                MaintenanceOdometerEditor(reading: reading, commit: commit)
            case .fill(let fill):
                MaintenanceFillEditor(fill: fill, suggested: item.suggested, commit: commit)
            case .rule(let rule, let component):
                MaintenanceRuleEditor(rule: rule, selectedComponent: component, components: item.components, recent: item.recent, commit: commit)
            case .component:
                MaintenanceComponentEditor(commit: commit)
            case .settings:
                MaintenanceSettingsEditor(settings: item.settings, commit: commit)
            }
        }
        .confirmationDialog("Удалить запись?", isPresented: $confirmsDeletion, titleVisibility: .visible,
                            presenting: pendingDelete) { deletion in
            Button("Удалить", role: .destructive) {
                Task {
                    do { try await commit(deletion.change) }
                    catch { self.error = error.localizedDescription }
                }
                pendingDelete = nil
            }
            Button("Отмена", role: .cancel) { pendingDelete = nil }
        } message: { _ in
            Text("Связанные вложения этой записи также будут удалены.")
        }
    }

    private enum QuickWork: String, CaseIterable, Identifiable {
        case oil = "Масло и масляный фильтр", frontPads = "Передние колодки", rearPads = "Задние колодки"
        case coolant = "Замена антифриза", airFilter = "Воздушный фильтр"
        case frontPadCheck = "Осмотр передних колодок", inspection = "Осмотр компонента", topUp = "Долив жидкости"
        var id: Self { self }

        var jobs: [MaintenanceWork] {
            switch self {
            case .oil: [.init(componentID: "engine-oil"), .init(componentID: "oil-filter")]
            case .frontPads: [.init(componentID: "front-pads", position: .all)]
            case .rearPads: [.init(componentID: "rear-pads", position: .all)]
            case .coolant: [.init(componentID: "coolant")]
            case .airFilter: [.init(componentID: "air-filter")]
            case .frontPadCheck: [.init(componentID: "front-pads", operation: .inspection, inspection: .init(position: .front))]
            case .inspection: [.init(componentID: "", operation: .inspection, inspection: .init())]
            case .topUp: [.init(componentID: "", operation: .topUp)]
            }
        }
    }

    private func quickWork(_ item: QuickWork, historical: Bool) {
        editor = .record(.init(date: historical ? .init() : .init(.now), work: item.jobs))
    }

    private func pageButton(_ target: Page, symbol: String) -> some View {
        Button { page = target } label: {
            Label(target.title, systemImage: symbol)
                .frame(maxWidth: .infinity, alignment: .leading)
        }.buttonStyle(GaugeActionStyle())
    }

    private func requestDeletion(_ deletion: Deletion) {
        pendingDelete = deletion
        confirmsDeletion = true
    }

    private var overview: some View {
        let statuses = MaintenanceDueEvaluator.statuses(ledger: ledger, current: counters)
        let pending = statuses.filter { $0.state.canRemind }
        return Group {
            GaugeSection(title: "Hyundai Elantra HD", headerID: "maintenance-odometer") {
                #if DEBUG
                if portal.testData { SourceIndicator(source: .simulator) }
                #endif
                LabeledContent("Последний пробег", value: estimate(counters.odometerKm, unit: "км", certainty: counters.odometerCertainty))
                if counters.odometerNeedsReview(at: .now) {
                    Text("Показание устарело. Сверьте пробег по одометру.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button("Записать пробег") { editor = .odometer(nil) }
                    .buttonStyle(GaugeActionStyle())
                    .accessibilityIdentifier("maintenance-add-odometer")
                DisclosureGroup("Пробег и моточасы подробнее") {
                    if let estimated = counters.estimatedOdometerKm {
                        LabeledContent("Оценка по поездкам", value: "≈" + number(estimated, unit: "км"))
                    }
                    LabeledContent("Ручные моточасы", value: estimate(counters.engineHours, unit: "ч", certainty: counters.engineHoursCertainty))
                    if let hours = counters.observedEngineHours {
                        LabeledContent("Записанная работа двигателя", value: number(hours, unit: "ч"))
                    }
                    if let seconds = portal.usage?.undatedObservedSeconds, seconds > 0 {
                        LabeledContent("Работа без достоверной даты", value: number(seconds / 3600, unit: "ч"))
                    }
                    if let distance = portal.usage?.undatedDistanceKm, distance > 0 {
                        LabeledContent("Пробег без достоверной даты", value: number(distance, unit: "км"))
                    }
                    if let seconds = portal.usage?.additionalRunTimeSeconds, seconds > 0 {
                        LabeledContent("Оценка до подключения", value: "≈" + number(seconds / 3600, unit: "ч"))
                    }
                }
                if !ledger.odometers.isEmpty {
                    DisclosureGroup("Показания и корректировки") {
                        ForEach(ledger.odometers.sorted(by: { $0.date > $1.date })) { reading in
                            itemRow(
                                title: number(reading.odometer.value, unit: "км") + (reading.correction ? " · корректировка" : ""),
                                detail: dateLabel(reading.date), edit: { editor = .odometer(reading) },
                                delete: { requestDeletion(.odometer(reading.id)) })
                        }
                    }
                }
            }
            GaugeSection(title: "Быстрые действия") {
                Menu {
                    ForEach(QuickWork.allCases) { item in
                        Button(item.rawValue) { quickWork(item, historical: false) }
                    }
                    Button("Другая работа") { editor = .record(nil) }
                } label: {
                    Label("Добавить работу", systemImage: "plus")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(GaugeActionStyle(emphasized: true))
                .accessibilityIdentifier("garage-quick-work")
                Button("Добавить заправку", systemImage: "fuelpump") { editor = .fill(nil) }
                    .buttonStyle(GaugeActionStyle())
                    .accessibilityIdentifier("maintenance-add-fill")
            }
            GaugeSection(title: "Ближайшее обслуживание", headerID: "garage-due") {
                if pending.isEmpty {
                    Text(ledger.rules.isEmpty ? "Добавьте историю работ и настройте сроки по своей сервисной книжке."
                        : "По заданным срокам срочных работ нет. Сроки с неполной историей пока не рассчитаны.")
                        .foregroundStyle(palette.muted)
                }
                dueGroup("Просрочено", entries: pending.filter { $0.state == .overdue })
                dueGroup("Требуется проверка", entries: pending.filter { [.requiresInspection, .replacementRecommended, .verifyOdometer].contains($0.state) })
                dueGroup("Ближайшие работы", entries: pending.filter { $0.state == .due || $0.state == .soon })
                Button("Регламент и напоминания") { editor = .settings }
                    .buttonStyle(GaugeActionStyle())
                    .accessibilityIdentifier("maintenance-settings")
                if let notice = portal.noticeMessage {
                    Text(notice).font(.footnote).foregroundStyle(palette.warning)
                }
            }
            GaugeSection(title: "Последние работы") {
                let records = ledger.records.sorted { $0.displayDate > $1.displayDate }
                ForEach(records.prefix(3)) { record in
                    Button {
                        openRecord(record.id)
                    } label: {
                        LabeledContent(recordTitle(record), value: valueDate(record.date))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("maintenance-recent-record")
                }
                if records.isEmpty {
                    Menu("Заполнить историю расходников") {
                        ForEach(QuickWork.allCases.prefix(5)) { item in
                            Button(item.rawValue) { quickWork(item, historical: true) }
                        }
                        Button("Заполнить позже", role: .cancel) {}
                    }.buttonStyle(GaugeActionStyle())
                    Text("Если дату или пробег не помните, оставьте их пустыми.")
                        .font(.footnote).foregroundStyle(palette.muted)
                }
                pageButton(.journal, symbol: "book")
            }
            GaugeSection(title: "Гараж") {
                pageButton(.catalog, symbol: "car")
                pageButton(.fills, symbol: "fuelpump")
                pageButton(.expenses, symbol: "rublesign.circle")
            }
        }
        .monospacedDigit()
    }

    @ViewBuilder private func dueGroup(_ title: String, entries: [MaintenanceDue]) -> some View {
        if !entries.isEmpty {
            Text(title).font(.subheadline.weight(.semibold))
            ForEach(entries.prefix(3)) { dueRow($0) }
            if entries.count > 3 {
                DisclosureGroup("Показать ещё \(entries.count - 3)") {
                    ForEach(entries.dropFirst(3)) { dueRow($0) }
                }
            }
        }
    }

    private var journal: some View {
        GaugeSection(title: "Записи обслуживания", headerID: "maintenance-journal") {
            Button("Добавить обслуживание") { editor = .record(nil) }
                .buttonStyle(GaugeActionStyle(emphasized: true))
                .accessibilityIdentifier("maintenance-add-record")
            if ledger.records.isEmpty {
                Text("Добавьте известную работу, даже если дата или пробег сохранились приблизительно.")
                    .foregroundStyle(palette.muted)
            }
            ForEach(ledger.records.sorted(by: { $0.displayDate > $1.displayDate })) { record in
                VStack(alignment: .leading, spacing: GaugeSpacing.small) {
                    itemRow(title: recordTitle(record), detail: recordSubtitle(record),
                            edit: { openRecord(record.id) }, delete: { requestDeletion(.record(record.id)) })
                    if let compareRecord, record.date.certainty == .exact,
                       let component = ledger.components.first(where: { component in
                           !component.comparableSignals.isEmpty && record.work.contains { $0.componentID == component.id }
                       }) {
                        Button("Показатели до и после") { compareRecord(record, component) }
                            .font(.subheadline)
                            .frame(minHeight: 44)
                    }
                    GaugeRule()
                }
                .accessibilityIdentifier("maintenance-record")
            }
            if ledger.attachmentBytes > 0 {
                LabeledContent("Место вложений", value: ByteCountFormatter.string(
                    fromByteCount: Int64(ledger.attachmentBytes), countStyle: .file))
            }
        }
    }

    private var fuel: some View {
        Group {
            GaugeSection(title: "Заправки", headerID: "maintenance-fills") {
                Button("Добавить заправку") { editor = .fill(nil) }
                    .buttonStyle(GaugeActionStyle(emphasized: true))
                    .accessibilityIdentifier("maintenance-add-fill")
                if ledger.fills.isEmpty {
                    Text("Сохраните объём, пробег и признак полного бака.").foregroundStyle(palette.muted)
                }
                ForEach(ledger.fills.sorted(by: { ($0.date.value ?? .distantPast) > ($1.date.value ?? .distantPast) })) { fill in
                    itemRow(title: number(fill.litres, unit: "л") + (fill.fullTank ? " · полный бак" : " · неполный бак"),
                            detail: [valueDate(fill.date), number(fill.odometer.value, unit: "км"), money(fill.knownCost)].joined(separator: " · "),
                            edit: { editor = .fill(fill) }, delete: { requestDeletion(.fill(fill.id)) })
                }
                let intervals = ledger.fuelIntervals
                if let interval = intervals.first {
                    fuelIntervalRow(interval)
                    if intervals.count > 1 {
                        DisclosureGroup("Другие полные интервалы") {
                            ForEach(intervals.dropFirst()) { item in fuelIntervalRow(item) }
                        }
                    }
                } else {
                    Text("Нужны две полные заправки с точным пробегом и все заправки между ними.")
                        .font(.footnote).foregroundStyle(palette.muted)
                }
            }
        }
        .monospacedDigit()
    }

    private var expenses: some View {
        let expenses = ledger.expenses
        return GaugeSection(title: "Внесённые расходы") {
                LabeledContent("Топливо", value: money(expenses.fuelMinor))
                LabeledContent("Обслуживание", value: money(expenses.maintenanceMinor))
                LabeledContent("Ремонт", value: money(expenses.repairMinor))
                LabeledContent("Всего известно", value: money(expenses.totalMinor))
                if let cost = expenses.knownCostPerKmMinor {
                    LabeledContent("По внесённым затратам", value: number(cost / 100, unit: "₽/км"))
                }
                if expenses.entriesWithUnknownCost > 0 {
                    Text("Часть стоимости не указана для \(expenses.entriesWithUnknownCost) работ или заправок.")
                        .font(.footnote).foregroundStyle(palette.muted)
                }
        }
        .monospacedDigit()
    }

    private func fuelIntervalRow(_ interval: MaintenanceFuelInterval) -> some View {
        VStack(alignment: .leading, spacing: GaugeSpacing.small) {
            LabeledContent("Фактический расход по заправкам", value: number(interval.litresPer100km, unit: "л/100 км"))
            Text("\(valueDate(interval.start.date)) — \(valueDate(interval.end.date)) · \(number(interval.distanceKm, unit: "км"))")
                .font(.footnote).foregroundStyle(palette.muted)

        }
    }

    private var catalog: some View {
        GaugeSection(title: "Компоненты", headerID: "maintenance-catalog") {
            Text("Обычные или тяжёлые условия выбирает владелец. Личный интервал можно задать для любой работы.")
                .font(.footnote).foregroundStyle(palette.muted)
            ForEach(MaintenanceCategory.allCases) { category in
                if category == .other {
                    catalogGroup("Колёса", components: ledger.components.filter(isWheelComponent))
                }
                let components = ledger.components.filter { $0.category == category && !isWheelComponent($0) }
                catalogGroup(category.title, components: components)
            }
            Button("Добавить свой компонент") { editor = .component }
                .buttonStyle(GaugeActionStyle())
        }
    }

    private func isWheelComponent(_ component: MaintenanceComponent) -> Bool {
        component.id.hasPrefix("tyre") || component.id.hasPrefix("wheel")
    }

    private func catalogGroup(_ title: String, components: [MaintenanceComponent]) -> some View {
        DisclosureGroup(title) {
            ForEach(components) { component in
                VStack(alignment: .leading, spacing: GaugeSpacing.small) {
                    Text(component.title).font(.headline)
                    Text(component.policy.title).font(.caption).foregroundStyle(palette.muted)
                    ForEach(ledger.rules.filter { $0.componentID == component.id }) { rule in
                        itemRow(title: rule.operation.title + " · " + rule.source.kind.title,
                                detail: ruleLimits(rule),
                                edit: { editor = .rule(rule, nil) }, delete: { requestDeletion(.rule(rule.id)) })
                    }
                    Button("Задать интервал") { editor = .rule(nil, component.id) }
                        .buttonStyle(GaugeActionStyle())
                    GaugeRule()
                }
            }
        }
    }

    private func dueRow(_ issue: MaintenanceDue) -> some View {
        VStack(alignment: .leading, spacing: GaugeSpacing.xsmall) {
            Text(issue.component.title).font(.headline)
            if let position = issue.position, position != .unspecified {
                Text(position.title).font(.caption).foregroundStyle(palette.muted)
            }
            Text(issue.state.title).font(.subheadline)
                .foregroundStyle(issue.state.rank >= 3 ? palette.warning : palette.muted)
            if let rule = issue.rule {
                Text(rule.source.kind.title + " · " + rule.operation.title)
                    .font(.caption).foregroundStyle(palette.muted)
            }
            let limits = [issue.dueDate.map(dateLabel),
                          issue.dueKm.map { number($0, unit: "км") },
                          issue.dueHours.map { number($0, unit: "ч") }].compactMap { $0 }
            if !limits.isEmpty {
                Text((issue.approximate ? "Ориентир · " : "") + limits.joined(separator: " · "))
                    .font(.caption)
            }
        }
    }

    private func itemRow(title: String, detail: String, edit: @escaping () -> Void, delete: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: GaugeSpacing.medium) {
            Button(action: edit) {
                VStack(alignment: .leading, spacing: GaugeSpacing.xsmall) {
                    Text(title).font(.headline).foregroundStyle(palette.text)
                    Text(detail).font(.caption).foregroundStyle(palette.muted)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Menu("Действия", systemImage: "ellipsis") {
                Button("Редактировать", action: edit)
                Button("Удалить", role: .destructive, action: delete)
            }
            .labelStyle(.iconOnly)
            .frame(minWidth: 44, minHeight: 44)
        }
    }

    private func recordTitle(_ record: MaintenanceRecord) -> String {
        let names = record.work.map { job in ledger.components.first { $0.id == job.componentID }?.title ?? job.componentID }
        return names.prefix(2).joined(separator: ", ") + (names.count > 2 ? " и ещё \(names.count - 2)" : "")
    }

    private func recordSubtitle(_ record: MaintenanceRecord) -> String {
        let jobs = record.work.map { $0.operation.title }
        return [valueDate(record.date), jobs.prefix(2).joined(separator: ", "), number(record.odometer.value, unit: "км")]
            .joined(separator: " · ")
    }

    private func ruleLimits(_ rule: MaintenanceRule) -> String {
        [rule.months.map { "\($0) мес." }, rule.distanceKm.map { number($0, unit: "км") },
         rule.engineHours.map { number($0, unit: "ч") }, rule.regime?.title].compactMap { $0 }.joined(separator: " · ")
    }

    private func valueDate(_ value: MaintenanceValue<Date>) -> String {
        guard let date = value.value else { return "Дата неизвестна" }
        return (value.certainty == .approximate ? "≈ " : "") + dateLabel(date)
    }

    private func dateLabel(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .omitted) }

    private func number(_ value: Double?, unit: String) -> String {
        guard let value else { return "—" }
        return "\(value.formatted(.number.precision(.fractionLength(0...2)))) \(unit)"
    }

    private func money(_ value: Int64?) -> String { number(value.map { Double($0) / 100 }, unit: "₽") }

    private func estimate(_ value: Double?, unit: String, certainty: MaintenanceCertainty) -> String {
        (certainty == .approximate ? "≈ " : "") + number(value, unit: unit)
    }

    private func openRecord(_ id: UUID) {
        Task {
            do {
                guard let saved = try await store.maintenanceRecord(id: id) else {
                    error = "Эта запись уже удалена."
                    return
                }
                editor = .record(saved)
            } catch { self.error = error.localizedDescription }
        }
    }

    private func reload() async {
        do {
            ledger = try await store.readMaintenance()
            loaded = true
            await refreshUsage()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func commit(_ change: MaintenanceChange) async throws {
        ledger = try await store.applyMaintenance(change)
        counters = ledger.odometerCounters()
        Task { await refreshUsage() }
    }

    private func refreshUsage() async {
        let anchor = ledger.latestOdometer?.date ?? .distantPast
        counters = ledger.odometerCounters()
        do {
            let usage = try await store.observedMaintenanceUsage(after: anchor)
            guard (ledger.latestOdometer?.date ?? .distantPast) == anchor else { return }
            counters = ledger.odometerCounters(observed: usage)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
