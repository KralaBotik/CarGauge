import CarGaugeCore
import SwiftUI
import Charts
import UniformTypeIdentifiers

struct OutsideLine: View {
    @ObservedObject var monitor: OutsideMonitor
    let now: Date
    let details: () -> Void
    var body: some View {
        if let item = monitor.current(at: now) {
            HStack(spacing: 8) {
                Button(action: details) {
                    let prefix = item.celsius < 0 ? "❄️ " : ""
                    Text(verbatim: "\(prefix)\(item.caption) \(item.degrees)")
                        .font(.subheadline.weight(.medium)).monospacedDigit()
                        .multilineTextAlignment(.leading)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("outside-temperature")
                if item.source != .obd { WeatherCredit().font(.caption) }
            }
        }
    }
}

struct OutsideSettingsButton: View {
    @ObservedObject var monitor: OutsideMonitor
    @State private var open = false
    var body: some View {
        Button { open = true } label: {
            HStack {
                Text("За бортом")
                Spacer()
                Text(monitor.mode.title).foregroundStyle(.secondary).font(.subheadline)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
            }
            .contentShape(Rectangle()).frame(minHeight: 44)
        }
        .accessibilityIdentifier("outside-settings")
        .sheet(isPresented: $open) { OutsideSettings(monitor: monitor) }
    }
}

private extension OutsideMode {
    var title: String {
        switch self {
        case .automatic: "Автоматически"
        case .obdOnly: "Только ЭБУ"
        case .nearbyFirst: "Сначала рядом"
        case .cityFirst: "Сначала город"
        case .off: "Выключено"
        }
    }

    var explanation: String {
        switch self {
        case .automatic: "Сначала ЭБУ, даже без сверки. Если нет ответа, показываем погоду рядом или в выбранном городе с подписью источника."
        case .obdOnly: "Только 0146, даже без сверки. Если нет свежего ответа, погода его не заменяет."
        case .nearbyFirst: "Разрешите геопозицию для погоды рядом. Запасные источники — ЭБУ, затем город."
        case .cityFirst: "Погода в выбранном городе. При отсутствии данных — ЭБУ."
        case .off: "Получение наружной температуры и запросы погоды отключены. История сохранена."
        }
    }
}

struct OutsideSettings: View {
    @ObservedObject var monitor: OutsideMonitor
    @Environment(\.dismiss) private var dismiss
    @State private var compare = false
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Источник", selection: Binding(get: { monitor.mode }, set: { monitor.setMode($0) })) {
                        ForEach(OutsideMode.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
                    }
                    .pickerStyle(.navigationLink)
                    .accessibilityIdentifier("outside-priority")
                } footer: { Text(monitor.mode.explanation) }
                if monitor.mode != .off {
                    Section {
                        TimelineView(.periodic(from: .now, by: 2)) { clock in
                            AirReadouts(monitor: monitor, now: clock.date)
                        }
                    } header: { Text("Сравнение температур") }
                    if monitor.mode == .obdOnly {
                        Section {
                            Toggle("Сравнивать с погодой", isOn: Binding(get: { monitor.compareCity },
                                                                      set: { monitor.setCompareCity($0) }))
                        } footer: { Text("Запрашивать погоду в выбранном городе для сравнения и истории.") }
                    }
                    if monitor.collectWeather { weather }
                    sensor
                }
            }
            .navigationTitle("За бортом")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }
    }

    @ViewBuilder private var weather: some View {
        Section {
            NavigationLink {
                CityPicker(monitor: monitor)
            } label: { LabeledContent("Город", value: monitor.city.name) }
            .accessibilityIdentifier("outside-city")
            if monitor.mode.usesLocation {
                Toggle("Примерная геопозиция", isOn: Binding(get: { monitor.locationEnabled },
                                                            set: { monitor.setLocation($0) }))
                .accessibilityIdentifier("outside-location")
                if monitor.locationDenied {
                    Text("Геопозиция запрещена в настройках iPhone. Доступна погода по городу.")
                        .font(.footnote)
                }
            }
            if let message = monitor.notice { Text(message).font(.footnote) }
        } header: {
            Text("Погода")
        } footer: {
            Text("Во время измерений CarGauge запрашивает погоду примерно раз в 15 минут. При разрешении и открытом приложении в Open-Meteo уходит разовая позиция с округлением до 0,1°. В остальных случаях используется город. В поездках координат нет.")
        }
        Attribution()
    }

    private var sensor: some View {
        Section {
            TimelineView(.periodic(from: .now, by: 5)) { context in
                let candidate = monitor.probe.candidate(at: context.date, tick: DriveClock.now)
                VStack(alignment: .leading, spacing: 6) {
                    if candidate != nil {
                        if !monitor.probe.stable { Text("Ждём повторный согласованный замер.") }
                        else if !monitor.confirmed { Text("При желании сравните с термометром.") }
                    } else if monitor.advertised == true {
                        Text("Поддержка заявлена. Свежего пригодного ответа пока нет.")
                    } else if monitor.advertised == false {
                        Text("Автомобиль не заявил поддержку 0146.")
                    } else { Text("Ожидаем данные автомобиля.") }
                    if monitor.confirmed {
                        Button("Отменить подтверждение", role: .destructive) { monitor.confirm(false) }
                    } else if monitor.probe.stable, candidate != nil {
                        Button("Сверить датчик") { compare = true }
                    }
                }
            }
            .confirmationDialog("На стоянке сравните 0146 с независимым уличным термометром вдали от нагретого двигателя. Показания совпадают?", isPresented: $compare, titleVisibility: .visible) {
                Button("Да, подтверждаю") { monitor.confirm(true) }
                Button("Отмена", role: .cancel) {}
            }
        } header: { Text("Сверка показания ЭБУ") }
        footer: { Text("Сверка относится к этому адаптеру в вашей машине и не доказывает наличие датчика. При переносе адаптера в другую машину отмените его и повторите сверку. Непроверенные данные и погода не участвуют в диагностике.") }
    }
}

private struct Attribution: View {
    var body: some View {
        Section {
            WeatherCredit()
            Link("Лицензия CC BY 4.0", destination: URL(string: "https://creativecommons.org/licenses/by/4.0/")!)
        } footer: {
            Text("Модельная температура воздуха на высоте 2 м. Для отображения округляется до целого градуса.")
        }
    }
}

private struct CityPicker: View {
    @ObservedObject var monitor: OutsideMonitor
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var matches: [WeatherCity] = []
    @State private var message: String?
    @State private var pending: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                TextField("Название города", text: $query).submitLabel(.search).onSubmit(search)
                Button("Найти", action: search).disabled(pending != nil || OutsideWeather.searchURL(query) == nil)
                if pending != nil { ProgressView() }
                if let message { Text(message).foregroundStyle(.secondary) }
                ForEach(matches, id: \.self) { city in
                    Button { monitor.setCity(city); dismiss() } label: {
                        VStack(alignment: .leading) {
                            Text(verbatim: city.name)
                            Text(verbatim: [city.admin1, city.country].compactMap { $0 }.joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: { Text("Для поиска в Open-Meteo отправляется только введённое название.") }
            Button("Выбрать Миасс") { monitor.setCity(.miass); dismiss() }
            Section {
                WeatherCredit()
                Link("Города · GeoNames", destination: URL(string: "https://www.geonames.org/")!)
            }
        }
        .navigationTitle("Город")
        .onDisappear { pending?.cancel(); pending = nil }
    }

    private func search() {
        guard pending == nil, let url = OutsideWeather.searchURL(query) else { return }
        matches = []
        message = nil
        pending = Task {
            defer { pending = nil }
            do {
                let data = try await OpenMeteoClient.get(url)
                try Task.checkCancellation()
                matches = try OutsideWeather.cities(data)
                if matches.isEmpty { message = "Город не найден" }
            } catch {
                if !Task.isCancelled { message = "Нет связи с поиском. Выбранный город сохранён." }
            }
        }
    }
}

struct OutsideHistory: View {
    let archive: TelemetryArchive
    let trip: Int64
    let records: [OutsideTemperature]
    @State private var open = false
    var body: some View {
        let latest = records.first
        Group {
            HStack {
                Button { open = true } label: {
                    HStack {
                        if let latest { Text("\(latest.caption) · \(latest.degrees)") }
                        else { Text("Сравнить температуры воздуха") }
                        Image(systemName: "chevron.right").font(.caption)
                    }.frame(minHeight: 44)
                }
                .accessibilityIdentifier("trip-outside")
                Spacer()
                if let latest, latest.source != .obd { WeatherCredit().font(.caption) }
            }
            .sheet(isPresented: $open) {
                NavigationStack {
                    List {
                        AirComparisonSection(archive: archive, trip: trip)
                        Section {
                            ForEach(records.indices, id: \.self) { index in
                                let item = records[index]
                                VStack(alignment: .leading) {
                                    OutsideCaption(item: item)
                                    Text("\(item.origin) · \(item.date.formatted(date: .abbreviated, time: .standard))")
                                        .foregroundStyle(.secondary).font(.footnote)
                                }
                            }
                        } header: { Text("Время исходных данных") }
                    }
                    .navigationTitle("За бортом")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { open = false }.accessibilityIdentifier("outside-history-close") } }
                }
            }
        }
    }
}

private struct AirReadouts: View {
    @ObservedObject var monitor: OutsideMonitor
    let now: Date

    private var inlet: String {
        guard let r = monitor.intake, let value = r.value, value.isFinite,
              r.isFresh(at: DriveClock.now, within: DriveSignal.intake.displayLifetime),
              (0..<DriveSignal.intake.displayLifetime).contains(now.timeIntervalSince(r.timestamp)) else { return "—" }
        return "\(Int(value)) °C"
    }

    var body: some View {
        let stats = monitor.responses
        let tick = DriveClock.now
        let ecu = monitor.probe.display(confirmed: monitor.confirmed, at: now, tick: tick)
        let model = monitor.weather.flatMap { $0.fresh(at: now) ? $0 : nil }
        VStack(alignment: .leading, spacing: 9) {
            LabeledContent("ЭБУ · 0146", value: ecu?.degrees ?? "—")
            if let ecu {
                Text(ecu.checkedECU ? "Сверено владельцем" : "Показание ЭБУ не проверено")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            LabeledContent("Впуск · 010F", value: inlet)
            LabeledContent { Text(model?.degrees ?? "—") } label: { WeatherCredit() }
            if let model {
                let minutes = Int(now.timeIntervalSince(model.date) / 60)
                Text("\(model.origin) · \(minutes) мин назад").font(.footnote).foregroundStyle(.secondary)
            }
            Divider()
            Text("Ответы 0146 за поездку").font(.subheadline.bold())
            LabeledContent("Успешно / ошибки", value: "\(stats.successes) / \(stats.failures)")
            if let last = stats.lastSuccess {
                LabeledContent("Ответ получен", value: last.timestamp.formatted(date: .omitted, time: .standard))
                if ecu != nil {
                    LabeledContent("Возраст ответа", value: driveDuration(tick - last.monotonic))
                }
                if ecu == nil, let v = last.value {
                    Text("Последнее значение ЭБУ · \(Int(v)) °C · \(last.timestamp.formatted(date: .abbreviated, time: .omitted))")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let reply = last.ambientReply {
                    HStack {
                        Text("HEX")
                        Spacer()
                        Text(verbatim: reply).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(Text(verbatim: "HEX " + reply))
                    .accessibilityIdentifier("ambient-hex")
                }
                if let low = stats.minimum, let high = stats.maximum {
                    LabeledContent("Мин. / макс.", value: "\(low) / \(high) °C")
                }
                if stats.lastFailed {
                    Text("Последний запрос без пригодного ответа.").foregroundStyle(.secondary)
                } else if ecu == nil {
                    Text("Нет свежего показания для экрана.").foregroundStyle(.secondary)
                }
                if stats.unchangedSeconds > 0 {
                    LabeledContent("Без изменений", value: driveDuration(stats.unchangedSeconds))
                }
            } else {
                Text("Нет успешных ответов.").foregroundStyle(.secondary)
            }
        }
        .font(.subheadline).monospacedDigit()
    }
}

private struct AirFile: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let bytes: Data
    init(bytes: Data) { self.bytes = bytes }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        bytes = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: bytes)
    }
}

private struct AirComparisonSection: View {
    let archive: TelemetryArchive
    let trip: Int64
    @State private var report: AirComparison?
    @State private var file: AirFile?
    @State private var exporting = false
    @State private var failure: String?

    var body: some View {
        Section {
            if let report {
                if !report.points.isEmpty {
                    AirChart(report: report)
                    Button("Сохранить JSON", systemImage: "square.and.arrow.up") {
                        Task {
                            do {
                                let data = try await Task.detached(priority: .utility) { try report.json() }.value
                                file = AirFile(bytes: data)
                                exporting = true
                            } catch { failure = "Не удалось создать файл." }
                        }
                    }
                    .accessibilityIdentifier("air-json")
                    .fileExporter(isPresented: $exporting, document: file, contentType: .json,
                                  defaultFilename: "CarGauge-Air-\(trip)") { result in
                        if case .failure = result { failure = "Не удалось сохранить файл." }
                        file = nil
                    }
                } else { Text("Нет замеров в этой поездке.") }
            } else if failure == nil { ProgressView() }
            if let failure { Text(failure).foregroundStyle(.secondary) }
        } header: { Text("Температуры · °C") }
        .task(id: trip) {
            do { report = try await archive.airComparison(trip: trip) }
            catch { failure = "Не удалось загрузить температуры." }
        }
    }
}

private struct AirChart: View {
    let report: AirComparison
    private func title(_ channel: AirComparison.Channel) -> String {
        switch channel {
        case .ambient: "ЭБУ 0146"
        case .intake: "Впуск"
        case .weather: "Погода"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Chart {
                ForEach(report.points.indices, id: \.self) { i in
                    let point = report.points[i]
                    if let value = point.celsius {
                        PointMark(x: .value("Время", point.timestamp), y: .value("°C", value))
                            .foregroundStyle(by: .value("Источник", title(point.channel)))
                            .symbol(by: .value("Источник", title(point.channel)))
                            .symbolSize(point.channel == .weather ? 60 : (point.channel == .ambient ? 20 : 6))
                    }
                }
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) {
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.hour().minute())
                }
            }
            .frame(height: 206)
            Text("Точки отмечают время исходных данных. Пропуски не заполнены.").font(.caption)
            if report.points.contains(where: { $0.quality == "unverifiedECU" }) {
                Text("Есть непроверенные показания ЭБУ.").font(.caption)
            }
            if report.points.contains(where: { $0.channel == .weather }) {
                HStack { WeatherCredit(); Text("· модель, 2 м") }.font(.caption)
            }
        }
    }
}
