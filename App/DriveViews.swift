import CarGaugeCore
import Charts
import SwiftUI

struct DriveDashboardReadings: View {
    @ObservedObject var drive: DriveMonitor
    @Environment(\.gaugePalette) private var palette

    @AppStorage("dashboard.fuel") private var showFuel = false
    var all = false

    var body: some View {
        let signals = drive.supported.filter {
            ![.rpm, .coolant, .ecuVoltage, .adapterVoltage, .ambient].contains($0) && (all || drive.visibleSignals.contains($0))
        }
        if all || showFuel || !signals.isEmpty {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let now = DriveClock.now
                if all || showFuel { fuel(at: now) }
                ForEach(signals) { signal in
                    LabeledContent(signal.title, value: liveValue(signal, at: now))
                }
            }
            .monospacedDigit()
        }
        if let storageError = drive.storageError {
            Text(all ? "Запись истории недоступна. \(storageError)" : "Не удалось сохранить историю")
                .font(.footnote).foregroundStyle(palette.warning)
        }
    }

    @ViewBuilder private func fuel(at now: Double) -> some View {
        let rate = drive.fuel?.validUntil.map { now < $0 } == true ? drive.fuel : nil
        let speed = drive.readings[.speed].flatMap { $0.isFresh(at: now, within: 3) ? $0.value : nil }
        let hourly = driveValue(rate?.litresPerHour, unit: "л/ч")
        let moving = driveValue(rate?.litresPer100km(speed: speed), unit: "л/100 км")
        if all {
            LabeledContent("Расход · оценка", value: hourly)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("Расход · оценка, \(hourly)"))
                .accessibilityIdentifier("live-fuel-rate")
            LabeledContent("В движении", value: moving)
            Text("Speed Density · экспериментальная оценка")
                .font(.caption).foregroundStyle(palette.muted)
            if rate == nil {
                Text(drive.targetProfileConfirmed
                     ? "Для оценки нужны свежие данные и замкнутый контур."
                     : "Ожидаем подтверждения профиля двигателя.")
                    .font(.caption).foregroundStyle(palette.muted)
            }
        } else {
            LabeledContent("Расход · оценка", value: (speed ?? 0) > 0 ? moving : hourly)
        }
    }

    private func liveValue(_ signal: DriveSignal, at time: Double) -> String {
        guard let reading = drive.readings[signal], reading.isFresh(at: time, within: signal.displayLifetime) else { return "—" }
        if signal == .fuelStatus, reading.bytes.count == 2 {
            let first = fuelSystemStatus(reading.bytes[0])
            let second = reading.bytes[1]
            return second == 0 ? first : "1 · \(first), 2 · \(fuelSystemStatus(second))"
        }
        if let value = reading.value { return driveValue(value, unit: signal.unit) }
        return reading.bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
    private func fuelSystemStatus(_ status: UInt8) -> String {
        switch status {
        case 1: "Условия замкнутого контура ещё не выполнены"
        case 2: "Замкнутый контур"
        case 4: "Открытый контур · режим движения"
        case 8, 16: "Ограниченный режим"
        default: "Неясный статус"
        }
    }

}

struct DriveHistorySection: View {
    @ObservedObject var drive: DriveMonitor
    @Environment(\.gaugePalette) private var palette
    @State private var trips: [RecordedTrip] = []
    @State private var selected: RecordedTrip?
    @State private var more = false
    @State private var size: Int64?
    @State private var message: String?
    @State private var calibration = false

    var body: some View {
        GaugeSection(title: "История поездок", headerID: "recorded-trips") {
            if trips.isEmpty { Text("Здесь появятся сохранённые поездки.").font(.subheadline) }
            ForEach(trips) { trip in
                Button { selected = trip } label: {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: GaugeSpacing.xsmall) {
                            Text(trip.startedAt, format: .dateTime.day().month().hour().minute().locale(Locale(identifier: "ru_RU"))).font(.headline)
                            Text("\(driveValue(trip.distanceKm, unit: "км")) · \(driveDuration(trip.elapsedSeconds))")
                                .font(.caption).foregroundStyle(palette.muted)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("recorded-trip")
            }
            if more { Button("Показать раньше") { Task { await load(append: true) } }.buttonStyle(GaugeActionStyle()) }
            if let message { Text(message).font(.footnote).foregroundStyle(palette.warning) }
            DisclosureGroup("Дополнительно") {
                if let size {
                    LabeledContent("Локальная база", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                        .accessibilityIdentifier("history-space")
                }
                Button("Калибровка по заправкам") { calibration = true }
                    .buttonStyle(GaugeActionStyle())
                    .accessibilityIdentifier("fuel-calibration")
            }
        }
        .task { await load(append: false) }
        .sheet(item: $selected) { DriveTripDetail(drive: drive, trip: $0) }
        .sheet(isPresented: $calibration) { DriveCalibrationView(drive: drive) }
    }

    private func load(append: Bool) async {
        do {
            #if DEBUG
            if !append, drive.isFixture, ProcessInfo.processInfo.arguments.contains("--daily-trip-fixture") {
                try await drive.archive.seedLongTripForUITest()
            }
            #endif
            let page = try await drive.archive.recentTrips(before: append ? trips.last?.id : nil, limit: 25)
            size = try await drive.archive.databaseSize()
            if append { trips += page } else { trips = page }
            more = page.count == 25
            message = nil
        } catch {
            message = error.localizedDescription
        }
    }
}

struct DriveTripDetail: View {
    let drive: DriveMonitor
    @State var trip: RecordedTrip
    var focusEventID: String? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.gaugePalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var selection: Double?
    @State private var outside: [OutsideTemperature] = []
    @State private var markers: [HistoryMarker] = []
    @State private var channels: Set<DriveSignal> = [.coolant]
    @State private var series: [DriveSignal: TripChartSeries] = [:]
    @State private var fuel: TripChartSeries?
    @State private var showFuel = false
    @State private var details = false
    @State private var gaps = 0
    @State private var message: String?

    var body: some View {
        GaugePage(spacing: GaugeSpacing.large) {
            HStack {
                VStack(alignment: .leading, spacing: GaugeSpacing.xsmall) {
                    Text("Поездка").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("trip-details")
                    Text(trip.startedAt.formatted(.dateTime.day().month().year().hour().minute().locale(Locale(identifier: "ru_RU"))))
                        .foregroundStyle(palette.muted).font(.subheadline)
                }
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark.circle.fill").font(.title2).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Закрыть")
            }
            #if DEBUG
            if drive.isFixture { SourceIndicator(source: .simulator) }
            #endif
            summary
            if trip.litres != nil {
                TripExpense(archive: drive.archive, trip: trip, testData: drive.isFixture)
            }
            OutsideHistory(archive: drive.archive, trip: trip.id, records: outside)
            if let fuel {
                if channels.contains(.coolant) {
                    plotSection(DriveSignal.coolant.title, unit: DriveSignal.coolant.unit, data: series[.coolant],
                                tolerance: DriveSignal.coolant.displayLifetime / 2, coolant: true)
                }
                channelMenu
                ForEach(DriveSignal.allCases.filter { $0 != .coolant && channels.contains($0) }) { signal in
                    plotSection(signal.title, unit: signal.unit, data: series[signal],
                                tolerance: min(3, signal.displayLifetime / 2))
                }
                if showFuel { plotSection("Расход · оценка", unit: "л/ч", data: fuel, tolerance: 3) }
            } else if message == nil {
                ProgressView("Загрузка графика")
            }
            if !markers.isEmpty { timelineSection }
            if let message { Text(message).font(.footnote).foregroundStyle(palette.warning) }
            GaugeRule()
            Button { details.toggle() } label: {
                HStack {
                    Text("Подробности записи")
                    Spacer()
                    Image(systemName: details ? "chevron.up" : "chevron.down")
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityValue(details ? "Развёрнуто" : "Свёрнуто")
            .accessibilityIdentifier("trip-more-summary")
            if details { metrics }
        }
        .task(id: channels) {
            do {
                repeat {
                    guard let snapshot = try await drive.archive.detail(tripID: trip.id, channels: channels) else {
                        message = "Запись поездки недоступна."
                        break
                    }
                    try Task.checkCancellation()
                    series = Dictionary(uniqueKeysWithValues: snapshot.plot.series.map { signal, points in
                        (signal, TripChartSeries(points, coolant: signal == .coolant))
                    })
                    fuel = TripChartSeries(snapshot.plot.fuel, coolant: false)
                    gaps = snapshot.plot.gaps
                    trip = snapshot.trip
                    message = nil
                    outside = try await drive.archive.outsideHistory(trip: snapshot.trip.id)
                    let events = try await drive.archive.historyMarkers(trip: snapshot.trip.id)
                    try Task.checkCancellation()
                    markers = events
                    if selection == nil, let focusEventID {
                        selection = markers.first { $0.id == focusEventID }?.elapsed
                    }
                    if snapshot.trip.finishReason != nil { break }
                    try await Task.sleep(for: .seconds(5))
                } while !Task.isCancelled
            } catch is CancellationError {
                // Dismissal and channel selection cancel the current reader.
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private var timelineSection: some View {
        GaugeSection(title: "События поездки") {
            ForEach(markers) { marker in
                Button { selection = marker.elapsed } label: {
                    Label(marker.title, systemImage: marker.kind == "servicing" ? "wrench" : "waveform.path.ecg")
                }
                .buttonStyle(GaugeActionStyle())
            }
        }
    }

    private func coverage(_ title: String, seconds: Double) -> some View {
        Text("\(title) \(driveDuration(seconds)) из \(driveDuration(trip.elapsedSeconds))")
            .font(.footnote).foregroundStyle(palette.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var summary: some View {
        VStack(spacing: GaugeSpacing.small) {
            LabeledContent("Время записи", value: driveDuration(trip.elapsedSeconds))
            LabeledContent("Расстояние", value: driveValue(trip.distanceKm, unit: "км"))
            if trip.distanceKm != nil && trip.distanceSeconds + 0.001 < trip.elapsedSeconds {
                coverage("Скорость записана за", seconds: trip.distanceSeconds)
            }
            LabeledContent("Топливо · оценка", value: driveVolume(trip.litres))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("Топливо, оценка, \(driveVolume(trip.litres))"))
                .accessibilityIdentifier("trip-fuel-volume")
            if trip.litres != nil && trip.fuelSeconds + 0.001 < trip.elapsedSeconds {
                coverage("Расход оценён за", seconds: trip.fuelSeconds)
            }
            if let start = trip.estimatedEngineStart, let connected = trip.connectedAt, start < connected {
                Text("До подключения двигатель работал около \(driveDuration(connected.timeIntervalSince(start))).")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .font(.footnote).foregroundStyle(palette.muted)
            }
        }
        .monospacedDigit()
    }

    private var metrics: some View {
        VStack(alignment: .leading, spacing: GaugeSpacing.medium) {
            LabeledContent("Подтверждённая работа двигателя", value: driveDuration(trip.observedEngineSeconds))
                .accessibilityIdentifier("trip-engine-time")
            LabeledContent("Холостой ход", value: trip.distanceSeconds > 0 ? driveDuration(trip.idleSeconds) : "—")
            LabeledContent("Максимальная скорость", value: driveValue(trip.peakSpeed, unit: "км/ч"))
            LabeledContent("Средний расход · оценка", value: driveValue(trip.averageLitresPer100km, unit: "л/100 км"))
            LabeledContent("На холостом ходу · оценка", value: driveVolume(trip.idleLitres))
            LabeledContent("Время с оценкой расхода", value: driveDuration(trip.fuelSeconds))
            LabeledContent("Время с данными скорости", value: driveDuration(trip.distanceSeconds))
            if fuel != nil {
                LabeledContent("Перерывы в записи поездки", value: String(gaps))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("Перерывы в записи поездки, \(gaps)"))
                    .accessibilityIdentifier("recording-gaps")
            }
            if let start = trip.estimatedEngineStart {
                LabeledContent("Запуск по 011F · оценка", value: start.formatted(.dateTime.hour().minute().second().locale(Locale(identifier: "ru_RU"))))
            }
            Text("Расстояние по скорости автомобиля и оценка топлива по Speed Density учитывают только записанные участки. Средний расход рассчитан там, где известны оба показателя. До подключения замеров нет.")
                .font(.footnote).foregroundStyle(palette.muted)
        }
        .monospacedDigit()
    }

    private var channelMenu: some View {
        Menu {
            Toggle("Расход · оценка", isOn: $showFuel)
            ForEach(DriveSignal.allCases.filter { !$0.unit.isEmpty }) { signal in
                Toggle(signal.title, isOn: Binding(get: { channels.contains(signal) }, set: { enabled in
                    if enabled { channels.insert(signal) } else { channels.remove(signal) }
                }))
            }
        } label: {
            Label("Выбрать графики", systemImage: "chart.xyaxis.line")
                .frame(minHeight: 44, alignment: .leading)
        }
        .accessibilityIdentifier("plot-channels")
    }

    private func plotSection(_ title: String, unit: String, data: TripChartSeries?,
                             tolerance: Double, coolant: Bool = false) -> some View {
        GaugeSection(title: "\(title), \(unit)", headerID: coolant ? "trip-temperature-chart" : nil) {
            if let data, let first = data.line.first, let last = data.line.last {
                if let selection {
                    LabeledContent(TripChartSeries.timeLabel(selection),
                                   value: driveValue(data.measurement(at: selection, tolerance: tolerance), unit: unit))
                        .monospacedDigit()
                } else if coolant {
                    let start = driveValue(first.value, unit: "")
                    let peak = driveValue(data.peak, unit: "")
                    let end = driveValue(last.value, unit: "")
                    Text("Первый замер \(start)° · Пик \(peak)° · Последний \(end)°")
                        .monospacedDigit().font(.subheadline).foregroundStyle(palette.muted)
                }
                graph(data, title: title, unit: unit, coolant: coolant)
                if data.breaks > 0 {
                    Text("Пропуски на графике · \(data.breaks)").font(.footnote).foregroundStyle(palette.muted)
                }
            } else {
                Text("За этот период данных нет.").font(.footnote).foregroundStyle(palette.muted)
            }
        }
    }

    private func graph(_ data: TripChartSeries, title: String, unit: String, coolant: Bool) -> some View {
        let ticks = TripChartSeries.timeTicks(seconds: trip.elapsedSeconds, compact: typeSize >= .xxLarge)
        return Chart {
            ForEach(data.line) { point in
                LineMark(x: .value("Секунды", point.time), y: .value(title, point.value),
                         series: .value("Участок", point.segment))
                    .lineStyle(StrokeStyle(lineWidth: coolant ? 2.5 : 1.8, lineJoin: .round))
                    .foregroundStyle(palette.accent)
                if data.singletons.contains(point.id) {
                    PointMark(x: .value("Секунды", point.time), y: .value(title, point.value))
                        .foregroundStyle(palette.accent).symbolSize(14)
                }
            }
            ForEach(markers) { marker in
                RuleMark(x: .value("Событие", marker.elapsed)).foregroundStyle(palette.warning.opacity(0.55))
            }
            if let selection {
                RuleMark(x: .value("Выбранное время", selection)).foregroundStyle(palette.muted)
            }
        }
        .chartXScale(domain: 0...max(trip.elapsedSeconds, 1))
        .chartYScale(domain: data.domain)
        .chartXSelection(value: $selection)
        .chartXAxis {
            AxisMarks(values: ticks) { mark in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                AxisValueLabel(anchor: mark.index == 0 ? .topLeading : mark.index == ticks.count - 1 ? .topTrailing : .top,
                               collisionResolution: .greedy) {
                    if let time = mark.as(Double.self) {
                        Text(TripChartSeries.timeLabel(time)).font(.caption.monospacedDigit())
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { mark in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                AxisValueLabel {
                    if let value = mark.as(Double.self) {
                        Text(driveValue(value, unit: "", precision: 2)).font(.caption.monospacedDigit())
                    }
                }
            }
        }
        .frame(height: coolant ? 194 : 156)
        .accessibilityLabel(title + ", " + unit)
    }
}

struct DriveSettingsSection: View {
    @ObservedObject var drive: DriveMonitor
    @State private var showsCalibration = false

    var body: some View {
        GaugeSection(title: "Показания автомобиля") {
            Button("Калибровка по заправкам") { showsCalibration = true }.buttonStyle(GaugeActionStyle())
        }
        .sheet(isPresented: $showsCalibration) { DriveCalibrationView(drive: drive) }
    }
}

struct DriveCalibrationView: View {
    @ObservedObject var drive: DriveMonitor
    @Environment(\.dismiss) private var dismiss
    @Environment(\.gaugePalette) private var palette
    @State private var state: FuelCalibrationState?
    @State private var odometer = ""
    @State private var litres = ""
    @State private var message: String?
    @State private var confirmsRestart = false
    @State private var confirmsReset = false
    @State private var confirmsCoverage = false

    var body: some View {
        GaugePage(spacing: GaugeSpacing.section) {
            Button("Закрыть") { dismiss() }.buttonStyle(GaugeActionStyle())
            GaugeHeading(title: "Калибровка расхода", subtitle: "Полный бак до и после интервала поездок.")
            #if DEBUG
            if drive.isFixture { SourceIndicator(source: .simulator) }
            #endif
            GaugeSection(title: "Заправка") {
                if let state {
                    LabeledContent("Множитель будущих оценок", value: driveValue(state.factor, unit: "×", precision: 3))
                    LabeledContent("Учтено интервалов", value: String(state.matchedFills))
                    if let initial = state.initialOdometer {
                        LabeledContent("Начальное показание", value: driveValue(initial, unit: "км"))
                    }
                }
                TextField("Одометр, км", text: $odometer).keyboardType(.decimalPad)
                if state?.initialOdometer != nil {
                    TextField("Долито до полного, л", text: $litres).keyboardType(.decimalPad)
                    Toggle("Я записал все работы двигателя между заправками", isOn: $confirmsCoverage)
                }
                Button(state?.initialOdometer == nil ? "Отметить полный бак" : "Учесть полную заправку") {
                    Task { await save(restart: false) }
                }
                .buttonStyle(GaugeActionStyle())
                .disabled(state?.initialOdometer != nil && !confirmsCoverage)
                if state?.initialOdometer != nil {
                    Button("Начать новый интервал") { confirmsRestart = true }.buttonStyle(GaugeActionStyle())
                }
                if let state, state.matchedFills > 0 {
                    Button("Сбросить коэффициент", role: .destructive) { confirmsReset = true }
                        .buttonStyle(GaugeActionStyle())
                }
                Text("Нужны все поездки между полными баками, включая прогрев, без пропусков расхода при работе двигателя. Пробег по скорости должен совпадать с одометром в пределах 10%. Не используйте неполные записи после автозапуска. Старая калибровка сохранена. Проверьте её, если ранее были пропуски.")
                    .font(.footnote).foregroundStyle(palette.muted)
                if let message { Text(message).font(.footnote) }
            }
        }
        .task {
            do { state = try await drive.archive.calibration() }
            catch { message = error.localizedDescription }
        }
        .confirmationDialog("Сбросить действующий коэффициент?", isPresented: $confirmsReset) {
            Button("Сбросить", role: .destructive) { Task { await reset() } }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Будущие оценки вернутся к исходной модели. Журнал топлива и рассчитанные ранее значения сохранятся.")
        }
        .confirmationDialog("Начать новый интервал?", isPresented: $confirmsRestart) {
            Button("Отметить полный бак") { Task { await save(restart: true) } }
            Button("Отмена", role: .cancel) {}
        }
    }

    private func reset() async {
        do {
            let changed = try await drive.archive.resetCalibration()
            state = changed
            drive.settingCalibration(changed)
            message = "Будущие оценки используют исходный коэффициент."
            odometer = ""
            litres = ""
            confirmsCoverage = false
        } catch { message = error.localizedDescription }
    }

    private func save(restart: Bool) async {
        guard let km = Double(odometer.replacingOccurrences(of: ",", with: ".")) else {
            message = FuelCalibrationError.invalid.errorDescription
            return
        }
        do {
            let changed: FuelCalibrationState
            if restart {
                changed = try await drive.archive.restartCalibration(odometer: km)
            } else if state?.initialOdometer == nil {
                changed = try await drive.archive.startCalibration(odometer: km)
            } else {
                guard let actual = Double(litres.replacingOccurrences(of: ",", with: ".")) else {
                    message = FuelCalibrationError.invalid.errorDescription
                    return
                }
                changed = try await drive.archive.finishCalibration(odometer: km, litres: actual, attestsCoverage: confirmsCoverage)
            }
            state = changed
            drive.settingCalibration(changed)
            message = "Заправка сохранена."
            odometer = ""
            litres = ""
            confirmsCoverage = false
        } catch {
            message = error.localizedDescription
        }
    }
}

struct DriveDiagnosticHistory: View {
    @ObservedObject var drive: DriveMonitor
    @State private var events: [String] = []

    var body: some View {
        DisclosureGroup("Автоматические проверки двигателя") {
            if events.isEmpty { Text("Подтверждённых результатов пока нет.").font(.footnote) }
            ForEach(events.indices, id: \.self) { index in
                Text(events[index]).font(.footnote)
            }
        }
        .task(id: drive.automaticReport?.id) { events = (try? await drive.archive.recentEvents()) ?? [] }
    }
}

private func driveValue(_ value: Double?, unit: String, precision: Int = 1) -> String {
    guard let value, value.isFinite else { return "—" }
    let text = value.formatted(.number.precision(.fractionLength(0...precision)).locale(Locale(identifier: "ru_RU")))
    return unit.isEmpty ? text : "\(text) \(unit)"
}

private func driveVolume(_ litres: Double?) -> String {
    guard let litres, litres.isFinite, litres >= 0 else { return "—" }
    if litres > 0 && litres < 0.001 { return "Менее 1 мл" }
    if litres > 0 && litres < 0.1 { return driveValue(litres * 1000, unit: "мл", precision: 0) }
    return driveValue(litres, unit: "л")
}

func driveDuration(_ seconds: Double) -> String {
    let value = Int(max(0, seconds.rounded()))
    if value < 60 { return "\(value) с" }
    if value < 3600 { return "\(value / 60) мин \(value % 60) с" }
    return "\(value / 3600) ч \((value % 3600) / 60) мин"
}
