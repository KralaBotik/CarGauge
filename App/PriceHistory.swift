import CarGaugeCore
import SwiftUI

struct PriceHistory: View {
    let archive: TelemetryArchive
    let prices: [OperatingPrice]
    let testData: Bool
    var initialDate: Date = .now
    @Environment(\.dismiss) private var dismiss
    @State private var date = Date()
    @State private var amount = ""
    @State private var editing: OperatingPrice?
    @State private var saving = false
    @State private var confirmDelete = false
    @State private var confirmEdit = false
    @State private var message: String?
    @FocusState private var focus: Bool

    private var price: Double? {
        let input = amount.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard input.range(of: #"^[0-9]{1,6}(\.[0-9]{1,2})?$"#, options: .regularExpression) != nil,
              let value = Double(input), value > 0 else { return nil }
        return value
    }

    var body: some View {
        NavigationStack {
            Form {
                #if DEBUG
                if testData { SourceIndicator(source: .simulator) }
                #endif
                Section {
                    HStack {
                        Text("Рублей за литр")
                        TextField("0,00", text: $amount)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .focused($focus)
                            .accessibilityLabel("Цена в рублях за литр")
                            .accessibilityIdentifier("price-rubles")
                    }
                    DatePicker("С какого момента", selection: $date, in: ...Date.now,
                               displayedComponents: [.date, .hourAndMinute])
                        .environment(\.locale, InsightFormat.locale)
                        .onTapGesture { focus = false }
                    if !amount.isEmpty && price == nil {
                        Text("Введите положительную цену с точностью до копейки.").foregroundStyle(.secondary)
                    }
                    if let message { Text(message).foregroundStyle(.red) }
                } header: {
                    Text(editing == nil ? "Новая цена" : "Изменить цену")
                } footer: {
                    Text("Цена действует до следующей записи. Изменения пересчитают стоимость поездок за этот промежуток. Суммы в чеках останутся прежними.")
                }

                Section("История цен") {
                    if editing != nil {
                        Button("Добавить другую цену") {
                            editing = nil
                            date = .now
                            amount = ""
                            message = nil
                        }
                    }
                    if prices.isEmpty {
                        Text("До первой цены стоимость неизвестна.").foregroundStyle(.secondary)
                    }
                    ForEach(prices) { entry in
                        Button {
                            editing = entry
                            date = entry.effective
                            amount = String(format: "%.2f", entry.rubles).replacingOccurrences(of: ".", with: ",")
                            message = nil
                            focus = true
                        } label: {
                            HStack {
                                Text(InsightFormat.date(entry.effective, time: true)).foregroundStyle(.primary)
                                Spacer()
                                Text(InsightFormat.value(entry.rubles, "₽", digits: 2)).monospacedDigit()
                                Image(systemName: entry.id == editing?.id ? "checkmark" : "pencil")
                            }.font(.subheadline)
                        }
                        .accessibilityIdentifier("price-entry")
                    }
                    if editing != nil {
                        Button("Удалить выбранную цену", role: .destructive) { confirmDelete = true }
                    }
                }
            }
            .disabled(saving)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Цена топлива").navigationBarTitleDisplayMode(.inline)
            .onAppear { date = min(initialDate, .now) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        focus = false
                        if editing == nil { Task { await save() } }
                        else { confirmEdit = true }
                    }
                    .disabled(price == nil || saving)
                    .accessibilityIdentifier("price-save")
                }
            }
            .confirmationDialog("Удалить цену и пересчитать поездки?", isPresented: $confirmDelete,
                                titleVisibility: .visible) {
                Button("Удалить цену", role: .destructive) { Task { await save(remove: true) } }
            }
            .confirmationDialog("Исправить цену для этих поездок?", isPresented: $confirmEdit, titleVisibility: .visible) {
                Button("Пересчитать") { Task { await save() } }
            }
        }
        .interactiveDismissDisabled(saving)
    }

    private func save(remove: Bool = false) async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            if remove, let editing { try await archive.removeOperatingPrice(id: editing.id) }
            else if let price { try await archive.setOperatingPrice(rubles: price, effective: Calendar.current.dateInterval(of: .minute, for: date)?.start ?? date, replacing: editing?.id) }
            else { return }
            dismiss()
        } catch { message = error.localizedDescription }
    }
}

struct TripExpense: View {
    let archive: TelemetryArchive
    let trip: RecordedTrip
    let testData: Bool
    @Environment(\.gaugePalette) private var palette
    @State private var amounts: OperatingTotals?
    @State private var edit = false
    @State private var prices: [OperatingPrice] = []
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let amounts, amounts.clockChanges > 0 {
                Text("Стоимость недоступна из-за смены системного времени.").font(.footnote)
            } else if let amounts, amounts.fuelSeconds > 0 {
                Button {
                    Task {
                        do {
                            prices = try await archive.operatingPrices()
                            edit = true
                        } catch { message = error.localizedDescription }
                    }
                } label: {
                    HStack {
                        InsightRow("Стоимость топлива", amounts.tripCost == nil ? "Задать цену" : InsightFormat.rubles(amounts.tripCost))
                        Image(systemName: "chevron.right").font(.caption)
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("trip-cost")
                if amounts.pricedSeconds > 0 && amounts.pricedSeconds + 0.001 < trip.elapsedSeconds {
                    Text("Оценка за \(driveDuration(amounts.pricedSeconds)) записи.")
                        .font(.footnote).foregroundStyle(palette.muted)
                }
                if let idle = amounts.idleCost {
                    InsightRow("Из них на холостом ходу", InsightFormat.rubles(idle))
                }
            }
            if let message { Text(message).font(.footnote).foregroundStyle(palette.warning) }
        }
        .task(id: trip.lastObservation) { await load() }
        .sheet(isPresented: $edit, onDismiss: { Task { await load() } }) {
            PriceHistory(archive: archive, prices: prices, testData: testData, initialDate: trip.startedAt)
        }
    }

    private func load() async {
        do {
            let result = try await archive.costOfTrip(id: trip.id)
            guard !Task.isCancelled else { return }
            message = nil
            amounts = result
        } catch {
            if !Task.isCancelled { message = error.localizedDescription }
        }
    }
}
