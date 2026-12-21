import CarGaugeCore
import SwiftUI

struct OutsideLine: View {
    @ObservedObject var monitor: OutsideMonitor
    let now: Date
    let details: () -> Void
    var body: some View {
        if let item = monitor.current(at: now) {
            HStack(spacing: 8) {
                Button(action: details) {
                    let prefix = item.celsius < 0 ? "❄️ " : ""
                    Text(verbatim: "\(prefix)\(item.city ?? "За бортом") \(item.degrees)")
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
        case .obdOnly: "Только автомобиль"
        case .nearbyFirst: "Сначала рядом"
        case .cityFirst: "Сначала город"
        case .off: "Выключено"
        }
    }

    var explanation: String {
        switch self {
        case .automatic: "Сначала проверенный датчик автомобиля, затем погода рядом с вами, если разрешена геопозиция. В остальных случаях — выбранный город."
        case .obdOnly: "Только подтверждённый датчик. Погода и геопозиция отключены."
        case .nearbyFirst: "Разрешите геопозицию для погоды рядом. Запасные источники — проверенный датчик, затем город."
        case .cityFirst: "Погода в выбранном городе. При отсутствии данных — проверенный датчик."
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
                    TimelineView(.periodic(from: .now, by: 10)) { clock in
                        if let value = monitor.current(at: clock.date) {
                            VStack(alignment: .leading, spacing: 6) {
                                OutsideCaption(item: value).font(.headline)
                                let age = Int(max(0, clock.date.timeIntervalSince(value.date)))
                                Text("\(value.origin) · \(age < 60 ? "меньше минуты" : "\(age / 60) мин") назад")
                                    .foregroundStyle(.secondary).font(.footnote)
                            }
                        } else {
                            Text("Нет свежих данных. Обновление во время измерений.").foregroundStyle(.secondary)
                        }
                    }
                    if monitor.mode.usesWeather { weather }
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
                    if let candidate {
                        Text("Ответ 0146 · \(candidate.degrees) · \(candidate.date.formatted(date: .omitted, time: .standard))")
                        if !monitor.probe.stable { Text("Ждём повторный согласованный замер.") }
                        else if !monitor.confirmed { Text("Требуется сверка с термометром.") }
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
        } header: { Text("Датчик автомобиля") }
        footer: { Text("Подтверждение относится к этому адаптеру в вашей машине. При переносе адаптера в другую машину отмените его и проверьте датчик заново. Погода из сети не участвует в диагностике.") }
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
    let records: [OutsideTemperature]
    @State private var open = false
    var body: some View {
        if let latest = records.first {
            HStack {
                Button { open = true } label: {
                    HStack {
                        Text("\(latest.city ?? "За бортом") · \(latest.degrees)")
                        Image(systemName: "chevron.right").font(.caption)
                    }.frame(minHeight: 44)
                }
                .accessibilityIdentifier("trip-outside")
                Spacer()
                if latest.source == .obd { Text("OBD").font(.caption) }
                else { WeatherCredit().font(.caption) }
            }
            .sheet(isPresented: $open) {
                NavigationStack {
                    List {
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
                        if records.contains(where: { $0.source != .obd }) { Attribution() }
                    }
                    .navigationTitle("За бортом")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { open = false }.accessibilityIdentifier("outside-history-close") } }
                }
            }
        }
    }
}
