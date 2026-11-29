import CarGaugeCore
import SwiftUI

private struct MaintenanceFieldFocus: EnvironmentKey {
    static var defaultValue: FocusState<UUID?>.Binding? { nil }
}

extension EnvironmentValues {
    var maintenanceFieldFocus: FocusState<UUID?>.Binding? {
        get { self[MaintenanceFieldFocus.self] }
        set { self[MaintenanceFieldFocus.self] = newValue }
    }
}

private struct MaintenanceFieldFocusModifier: ViewModifier {
    @Environment(\.maintenanceFieldFocus) private var focus
    @State private var token = UUID()

    @ViewBuilder func body(content: Content) -> some View {
        if let focus { content.focused(focus, equals: token) }
        else { content }
    }
}

typealias MaintenanceCommit = @MainActor (MaintenanceChange) async throws -> Void

@MainActor
struct MaintenanceEditorForm<Content: View>: View {
    let title: String
    var identifier: String
    var saveIdentifier = "maintenance-save"
    var saveBlocked = false
    let save: @MainActor () async throws -> Void
    @ViewBuilder var content: Content

    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var saving = false
    @FocusState private var fieldFocus: UUID?

    var body: some View {
        NavigationStack {
            Form {
                content.disabled(saving)
            }
            .environment(\.maintenanceFieldFocus, $fieldFocus)
            .scrollDismissesKeyboard(.interactively)
            .accessibilityIdentifier(identifier)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        guard !saving, !saveBlocked else { return }
                        fieldFocus = nil
                        saving = true
                        Task {
                            defer { saving = false }
                            do {
                                try await save()
                                dismiss()
                            } catch {
                                self.error = error.localizedDescription
                            }
                        }
                    }
                    .disabled(saving || saveBlocked)
                    .accessibilityIdentifier(saveIdentifier)
                }
            }
            .interactiveDismissDisabled(saving)
            .alert("Запись не сохранена", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("Продолжить редактирование", role: .cancel) { error = nil }
            } message: {
                Text(error ?? "")
            }
        }
    }
}

struct ServiceTextField: View {
    let title: String
    @Binding var text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline)
            TextField(title, text: $text, prompt: Text("Не указано"), axis: .vertical)
                .modifier(MaintenanceFieldFocusModifier())
                .accessibilityIdentifier(title)
        }
    }
}

struct MaintenanceNumberField: View {
    let title: String
    @Binding var value: Double?
    var identifier: String? = nil
    @State private var text: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline)
            TextField(title, text: Binding(get: {
                if let text, !text.isEmpty || value == nil { return text }
                return value.map { $0.formatted(.number.grouping(.never).precision(.fractionLength(0...6))) } ?? ""
            }, set: { input in
                text = input
                let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
                value = trimmed.isEmpty ? nil : Double(trimmed.replacingOccurrences(of: ",", with: ".")) ?? .nan
            }), prompt: Text("Не указано"))
            .keyboardType(.decimalPad)
            .modifier(MaintenanceFieldFocusModifier())
            .accessibilityIdentifier(identifier ?? title)
        }
    }
}

struct MaintenanceMoneyField: View {
    let title: String
    @Binding var value: Int64?

    var body: some View {
        MaintenanceNumberField(title: title, value: Binding(
            get: { value.map { Double($0) / 100 } },
            set: { amount in
                value = amount.map { major in Int64(exactly: (major * 100).rounded()) ?? -1 }
            }
        ))
    }
}

struct MaintenanceIntegerField: View {
    let title: String
    @Binding var value: Int?

    var body: some View {
        MaintenanceNumberField(title: title, value: Binding(
            get: { value.map(Double.init) },
            set: { number in value = number.map { Int(exactly: $0) ?? -1 } }
        ))
    }
}

struct MaintenanceBasisNumber: View {
    let title: String
    @Binding var value: MaintenanceValue<Double>
    var identifier: String? = nil
    var required = false

    var body: some View {
        Picker(title, selection: Binding(
            get: { required && value.certainty == .unknown ? .exact : value.certainty },
            set: { certainty in
                if certainty == .unknown { value = .init() }
                else { value.certainty = certainty }
            }
        )) {
            ForEach(MaintenanceCertainty.allCases.filter { !required || $0 != .unknown }) {
                Text($0.title).tag($0)
            }
        }
        if required || value.certainty != .unknown {
            MaintenanceNumberField(title: title, value: Binding(
                get: { value.value },
                set: { number in
                    value.value = number
                    if value.certainty == .unknown { value.certainty = .exact }
                }
            ), identifier: identifier)
        }
    }
}

struct MaintenanceBasisDate: View {
    let title: String
    @Binding var value: MaintenanceValue<Date>
    var includesTime = false

    var body: some View {
        Picker(title, selection: Binding(get: { value.certainty }, set: { certainty in
            value = certainty == .unknown ? .init() : .init(value.value ?? .now, certainty: certainty)
        })) {
            ForEach(MaintenanceCertainty.allCases) { Text($0.title).tag($0) }
        }
        if value.certainty != .unknown {
            DatePicker(title, selection: Binding(get: { value.value ?? .now }, set: { value.value = $0 }),
                       in: ...Date.now, displayedComponents: includesTime ? [.date, .hourAndMinute] : .date)
        }
    }
}

@MainActor
struct MaintenanceOdometerEditor: View {
    @State private var draft: MaintenanceOdometer
    let commit: MaintenanceCommit

    init(reading: MaintenanceOdometer?, commit: @escaping MaintenanceCommit) {
        _draft = State(initialValue: reading ?? .init(odometer: .init()))
        self.commit = commit
    }

    var body: some View {
        MaintenanceEditorForm(title: "Одометр", identifier: "maintenance-odometer-editor",
                              saveIdentifier: "maintenance-save-odometer", save: { try await commit(.saveOdometer(draft)) }) {
            Section {
                MaintenanceNumberField(title: "Пробег, км", value: Binding(
                    get: { draft.odometer.value }, set: { draft.odometer = .init($0, certainty: draft.odometer.certainty == .approximate ? .approximate : .exact) }
                ), identifier: "maintenance-odometer-value")
                DisclosureGroup("Дополнительно") {
                    DatePicker("Когда записано", selection: $draft.date, in: ...Date.now)
                    Toggle("Примерный пробег", isOn: Binding(get: { draft.odometer.certainty == .approximate },
                        set: { draft.odometer.certainty = $0 ? .approximate : .exact }))
                    MaintenanceBasisNumber(title: "Моточасы, ч", value: $draft.engineHours)
                    Toggle("Корректировка одометра", isOn: $draft.correction)
                    ServiceTextField(title: "Комментарий", text: $draft.comment)
                }
            } footer: {
                Text("Введите показание с приборной панели.")
            }
        }
    }
}

struct ServiceMileageField: View {
    @Binding var value: MaintenanceValue<Double>
    let suggested: MaintenanceOdometer?
    var body: some View {
        MaintenanceNumberField(title: "Одометр, км", value: Binding(
            get: { value.value },
            set: { value = .init($0, certainty: value.certainty == .approximate ? .approximate : .exact) }))
        if value.value == nil, let suggested, let km = suggested.odometer.value {
            Button("Вставить \(km.formatted(.number)) км из журнала") { value = suggested.odometer }
                .frame(minHeight: 44)
            Text("Ручное показание · " + suggested.date.formatted(date: .abbreviated, time: .omitted))
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

@MainActor
struct MaintenanceFillEditor: View {
    @State private var draft: MaintenanceFill
    @State private var volume: Double?
    let suggested: MaintenanceOdometer?
    let commit: MaintenanceCommit

    init(fill: MaintenanceFill?, suggested: MaintenanceOdometer?, commit: @escaping MaintenanceCommit) {
        var input = fill ?? .init(date: .init(.now), odometer: .init(), litres: 0, fullTank: false)
        let volume = input.derivedField == .litres ? nil : fill?.litres
        if input.derivedField == .price { input.unitPriceMinor = nil }
        if input.derivedField == .total { input.totalMinor = nil }
        _draft = State(initialValue: input)
        _volume = State(initialValue: volume)
        self.suggested = suggested
        self.commit = commit
    }

    private var purchase: FuelPurchase? {
        FuelPurchase(litres: volume, priceMinor: draft.unitPriceMinor, totalMinor: draft.totalMinor)
    }

    var body: some View {
        MaintenanceEditorForm(title: "Заправка", identifier: "maintenance-fill-editor",
                              saveIdentifier: "maintenance-save-fill", save: {
            guard let purchase else { throw MaintenanceValidationError.inconsistentFuelPurchase }
            var saved = draft
            saved.litres = purchase.litres
            saved.unitPriceMinor = purchase.priceMinor
            saved.totalMinor = purchase.totalMinor
            saved.derivedField = purchase.derivedField
            try await commit(.saveFill(saved))
        }) {
            Section {
                MaintenanceNumberField(title: "Объём, л", value: $volume, identifier: "maintenance-fill-litres")
                MaintenanceMoneyField(title: "Стоимость, ₽", value: $draft.totalMinor)
                MaintenanceMoneyField(title: "Цена за литр, ₽/л", value: $draft.unitPriceMinor)
                if let purchase, volume == nil {
                    calculated("Объём", purchase.litres.formatted(.number.precision(.fractionLength(0...3))) + " л")
                } else if let purchase, draft.totalMinor == nil, let cents = purchase.totalMinor {
                    calculated("Стоимость", (Double(cents) / 100).formatted(.currency(code: "RUB")))
                } else if let purchase, draft.unitPriceMinor == nil, let cents = purchase.priceMinor {
                    calculated("Цена за литр", (Double(cents) / 100).formatted(.currency(code: "RUB")) + "/л")
                }
                Toggle("Полный бак", isOn: $draft.fullTank)
                ServiceMileageField(value: $draft.odometer, suggested: suggested)
                if volume != nil, draft.totalMinor != nil, draft.unitPriceMinor != nil, purchase == nil {
                    Text("Литры, цена и стоимость расходятся. Очистите одно поле для пересчёта.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Укажите два значения из трёх, чтобы посчитать третье. Стоимость и пробег можно оставить пустыми.")
            }
            Section {
                DisclosureGroup("Дополнительно") {
                    MaintenanceBasisDate(title: "Дата заправки", value: $draft.date, includesTime: true)
                    Toggle("Это отдельная покупка", isOn: Binding(
                        get: { draft.independentPurchaseConfirmed == true },
                        set: { draft.independentPurchaseConfirmed = $0 }
                    ))
                    ServiceTextField(title: "Тип топлива", text: $draft.fuel)
                    ServiceTextField(title: "Комментарий", text: $draft.comment)
                }
            }
        }
    }

    private func calculated(_ title: String, _ value: String) -> some View {
        LabeledContent(title + " · расчёт", value: value)
            .accessibilityIdentifier("fuel-calculated-field")
    }
}

@MainActor
struct MaintenanceRuleEditor: View {
    let components: [MaintenanceComponent]
    let recent: [String]
    @State private var draft: MaintenanceRule
    let commit: MaintenanceCommit

    init(rule: MaintenanceRule?, selectedComponent: String?, components: [MaintenanceComponent], recent: [String],
         commit: @escaping MaintenanceCommit) {
        self.components = components
        self.recent = recent
        let component = components.first { $0.id == selectedComponent } ?? components.first
        let action: MaintenanceOperation = component?.policy == .replacement ? .replacement : .inspection
        _draft = State(initialValue: rule ?? .init(componentID: component?.id ?? "", operation: action))
        self.commit = commit
    }

    var body: some View {
        MaintenanceEditorForm(title: "Интервал", identifier: "maintenance-rule-editor",
                              save: { try await commit(.saveRule(draft)) }) {
            Section("Планируемая работа") {
                MaintenanceComponentField(selection: $draft.componentID, components: components, recent: recent)
                Picker("Вид работы", selection: $draft.operation) {
                    ForEach(MaintenanceOperation.allCases.filter { $0 != .topUp }) { Text($0.title).tag($0) }
                }
                Picker("Условия", selection: $draft.regime) {
                    Text("Любые").tag(Optional<MaintenanceRegime>.none)
                    ForEach(MaintenanceRegime.allCases) { Text($0.title).tag(Optional($0)) }
                }
            }
            Section("Срок по первому из ограничений") {
                MaintenanceIntegerField(title: "Месяцы", value: $draft.months)
                MaintenanceNumberField(title: "Километры", value: $draft.distanceKm)
                MaintenanceNumberField(title: "Моточасы", value: $draft.engineHours)
            }
            Section(draft.source.kind.title) {
                ServiceTextField(title: "Документ или причина выбора", text: $draft.source.citation)
                ServiceTextField(title: "К каким условиям относится", text: $draft.source.applicability)
                if let reference = draft.source.reference { Link("Источник", destination: reference) }
            }
        }
    }
}

@MainActor
struct MaintenanceComponentEditor: View {
    @State private var component = MaintenanceComponent(title: "", category: .other, policy: .condition)
    let commit: MaintenanceCommit

    var body: some View {
        MaintenanceEditorForm(title: "Свой компонент", identifier: "maintenance-component-editor",
                              save: { try await commit(.saveComponent(component)) }) {
            Section("Каталог") {
                ServiceTextField(title: "Название", text: $component.title)
                Picker("Группа", selection: $component.category) {
                    ForEach(MaintenanceCategory.allCases) { Text($0.title).tag($0) }
                }
                Picker("Стратегия обслуживания", selection: $component.policy) {
                    ForEach(MaintenancePolicy.allCases) { Text($0.title).tag($0) }
                }
            }
        }
    }
}

@MainActor
struct MaintenanceSettingsEditor: View {
    @State private var draft: MaintenanceSettings
    let commit: MaintenanceCommit

    init(settings: MaintenanceSettings, commit: @escaping MaintenanceCommit) {
        _draft = State(initialValue: settings)
        self.commit = commit
    }

    var body: some View {
        MaintenanceEditorForm(title: "Регламент", identifier: "maintenance-settings-editor",
                              save: { try await commit(.settings(draft)) }) {
            Section("Условия эксплуатации") {
                Picker("Профиль", selection: $draft.regime) {
                    ForEach(MaintenanceRegime.allCases) { Text($0.title).tag($0) }
                }
                Text("Короткие поездки, длительный холостой ход, холод и дорожная соль могут повлиять на выбор профиля. Сверьте руководство своего рынка.")
                    .font(.footnote)
            }
            Section("Заблаговременность") {
                Toggle("Напоминания об обслуживании", isOn: $draft.notify)
                MaintenanceIntegerField(title: "До срока, дней", value: Binding(
                    get: { draft.leadDays }, set: { draft.leadDays = $0 ?? 0 }))
                MaintenanceNumberField(title: "До срока, км", value: Binding(
                    get: { draft.leadKm }, set: { draft.leadKm = $0 ?? 0 }))
                MaintenanceNumberField(title: "До срока, моточасы", value: Binding(
                    get: { draft.leadHours }, set: { draft.leadHours = $0 ?? 0 }))
            }
            Section("Источник интервалов") {
                Text("Для точного рынка этой Elantra заводской график пока не подтверждён. Интервалы пользователя доступны в каталоге.")
                    .font(.footnote)
            }
        }
    }
}
