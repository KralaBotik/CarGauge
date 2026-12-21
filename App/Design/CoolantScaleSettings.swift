import CarGaugeCore
import SwiftUI

struct CoolantScaleSettings: View {
    @ObservedObject var model: DashboardModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var edit: Edit?
    @State private var reset = false
    @State private var saveFailed = false

    private struct Edit: Identifiable {
        let id = UUID()
        let index: Int?
        let band: CoolantScale.Band
    }

    var body: some View {
        NavigationStack {
            let scale = model.scale
            List {
                Section {
                    ForEach(scale.bands.indices, id: \.self) { i in
                        bandButton(i, in: scale)
                    }
                    Button {
                        let available = availableEdges(in: model.scale)
                        guard let start = available.min(by: { abs($0 - 50) < abs($1 - 50) }) else { return }
                        edit = Edit(index: nil, band: .init(start, .init("🚙", "", .blue)))
                    } label: {
                        Label("Добавить диапазон", systemImage: "plus")
                    }
                    .disabled(model.scale.bands.count >= 32)
                    .accessibilityIdentifier("add-band")
                } footer: {
                    Text("Это личные подписи к температуре охлаждающей жидкости. Они не показывают температуру масла и не определяют допустимую нагрузку. Предупреждения имеют приоритет.")
                }
                Button("Восстановить стандартные", role: .destructive) { reset = true }
                    .disabled(model.scale == .standard)
                    .accessibilityIdentifier("reset-scale")
            }
            .navigationTitle("Температурные состояния")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }.accessibilityIdentifier("close-scale")
                }
            }
            .sheet(item: $edit) { item in
                BandEditor(scale: model.scale, index: item.index, band: item.band,
                           warning: model.thresholds.warning, commit: { try model.setScale($0) })
            }
            .confirmationDialog("Вернуть восемь стандартных диапазонов?", isPresented: $reset, titleVisibility: .visible) {
                Button("Восстановить", role: .destructive) {
                    do { try model.setScale(.standard) } catch { saveFailed = true }
                }
            }
            .alert("Не удалось сохранить шкалу", isPresented: $saveFailed) { Button("Закрыть") {} }
        }
    }

    private func bandButton(_ index: Int, in scale: CoolantScale) -> some View {
        let band = scale.bands[index]
        let label = rangeTitle(band.lower, scale.upper(at: index))
        return Button {
            edit = Edit(index: index, band: band)
        } label: {
            HStack(spacing: 12) {
                Text(verbatim: band.badge.emoji).font(.title2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: band.badge.title).font(.body.weight(.medium))
                    Text(verbatim: label).font(.subheadline.monospacedDigit())
                        .foregroundStyle(band.badge.tint.color(scheme))
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(.secondary)
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "\(band.badge.title), \(label)"))
        .accessibilityIdentifier("band-\(index)")
    }
}

private func availableEdges(in scale: CoolantScale) -> [Int] {
    let used = Set(scale.bands.map(\.lower))
    return CoolantScale.domain.filter { !used.contains($0) }
}

private func rangeTitle(_ lower: Int, _ upper: Int) -> String {
    if lower == -40 && upper == 215 { return "Любая температура" }
    if lower == upper { return "\(lower) °C" }
    if lower == -40 { return "Ниже \(upper + 1) °C" }
    if upper == 215 { return "От \(lower) °C" }
    return "\(lower)…\(upper) °C"
}

private struct BandEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    let scale: CoolantScale
    let index: Int?
    let warning: Int
    let commit: (CoolantScale) throws -> Void
    let choices: [Int]
    @State private var draft: CoolantScale.Band
    @State private var deleting = false
    @State private var saveFailed = false

    init(scale: CoolantScale, index: Int?, band: CoolantScale.Band, warning: Int,
         commit: @escaping (CoolantScale) throws -> Void) {
        self.scale = scale
        self.index = index
        self.warning = warning
        self.commit = commit
        self.choices = index.map { Array(scale.editingRange(at: $0)) } ?? availableEdges(in: scale)
        _draft = State(initialValue: band)
    }

    private var proposal: CoolantScale? {
        if let index { return scale.editing(index, with: draft) }
        return scale.inserting(draft)
    }

    private var upper: Int {
        if let index { return scale.upper(at: index) }
        return (scale.bands.first { $0.lower > draft.lower }?.lower ?? 216) - 1
    }

    var body: some View {
        NavigationStack {
            Form {
                preview
                boundaries
                labels
                colors
                if let index, scale.bands.count > 1 {
                    Button("Удалить диапазон", role: .destructive) { deleting = true }
                        .accessibilityIdentifier("remove-band")
                        .confirmationDialog("Соседний диапазон займёт его место.", isPresented: $deleting, titleVisibility: .visible) {
                            Button("Удалить", role: .destructive) { save(scale.removing(index)) }
                        }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(index == nil ? "Новый диапазон" : "Диапазон")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }.accessibilityIdentifier("cancel-band")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") { save(proposal) }
                        .disabled(proposal == nil)
                        .accessibilityIdentifier("save-band")
                }
            }
            .alert("Не удалось сохранить диапазон", isPresented: $saveFailed) { Button("Закрыть") {} }
        }
    }

    private var preview: some View {
        let temperature = draft.lower + (upper - draft.lower) / 2
        return Section("Предпросмотр") {
            VStack(spacing: 4) {
                CoolantNumber(temperature: temperature, size: 46, emoji: draft.badge.emoji)
                Text(verbatim: draft.badge.title.isEmpty ? "Подпись" : draft.badge.title)
                    .font(.headline).multilineTextAlignment(.center)
                if !draft.badge.shortTitle.isEmpty {
                    Text("Карточка · \(draft.badge.compactTitle)").font(.caption)
                }
            }
            .foregroundStyle(draft.badge.tint.color(scheme))
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("band-preview")
        }
    }

    private var boundaries: some View {
        let position = Binding<Int>(
            get: { choices.firstIndex(of: draft.lower) ?? 0 },
            set: { draft.lower = choices[$0] })
        return Section {
            if choices.count > 1 {
                Stepper(value: position, in: 0...(choices.count - 1)) {
                    Text(verbatim: rangeTitle(draft.lower, upper)).monospacedDigit()
                }
                .accessibilityIdentifier("band-boundary")
                Slider(value: Binding(get: { Double(position.wrappedValue) },
                                      set: { position.wrappedValue = Int($0.rounded()) }),
                       in: 0...Double(choices.count - 1), step: 1)
                    .accessibilityLabel("Начало диапазона")
                    .accessibilityValue(Text("\(draft.lower) °C"))
            } else {
                Text(verbatim: rangeTitle(draft.lower, upper))
            }
        } header: {
            Text("Температура ОЖ")
        } footer: {
            Text(index == 0 ? "Верхняя граница зависит от следующего диапазона." :
                 "Измените начало диапазона. Соседние границы сдвинутся автоматически.")
            if upper >= warning {
                Text("При срабатывании предупреждения его текст, значок и цвет заменят ваши.")
            }
        }
    }

    private var labels: some View {
        Section {
            HStack {
                Text("Эмодзи")
                Spacer()
                TextField("🚙", text: $draft.badge.emoji)
                    .font(.title2).multilineTextAlignment(.trailing)
                    .frame(width: 84).autocorrectionDisabled()
                    .onChange(of: draft.badge.emoji) { previous, value in
                        if value.count > 1 {
                            draft.badge.emoji = String(value.hasSuffix(previous) ? value.prefix(1) : value.suffix(1))
                        }
                    }
                    .accessibilityIdentifier("band-emoji")
            }
            VStack(alignment: .leading) {
                Text("Подпись").font(.caption).foregroundStyle(.secondary)
                TextField("До 60 символов", text: $draft.badge.title, axis: .vertical)
                    .lineLimit(1...4).accessibilityIdentifier("band-title")
            }
            if draft.badge.title.count > 20 || !draft.badge.shortTitle.isEmpty {
                VStack(alignment: .leading) {
                    Text("Для компактной карточки").font(.caption).foregroundStyle(.secondary)
                    TextField("До 20 символов", text: $draft.badge.shortTitle)
                        .accessibilityIdentifier("band-short")
                }
            }
        } footer: {
            if !CoolantBadge.isEmoji(draft.badge.emoji) {
                Text("Выберите один эмодзи на клавиатуре iPhone.")
            } else if draft.badge.title.count > 20 && draft.badge.shortTitle.isEmpty {
                Text("Добавьте короткую подпись для CarPlay и виджета.")
            } else if !draft.badge.isValid {
                Text("Введите подпись без переносов и пробелов по краям. Максимум 60 символов, для карточки — 20.")
            }
        }
    }

    private var colors: some View {
        Section("Цвет показания") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 5)) {
                ForEach(CoolantTint.allCases, id: \.self) { tint in
                    Button { draft.badge.tint = tint } label: {
                        Circle().fill(tint.color(scheme)).frame(width: 32, height: 32)
                            .overlay {
                                if draft.badge.tint == tint {
                                    Image(systemName: "checkmark").font(.headline)
                                        .foregroundStyle(scheme == .dark ? Color.black : Color.white)
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(tint.name))
                    .accessibilityAddTraits(draft.badge.tint == tint ? .isSelected : [])
                }
            }
        }
    }

    private func save(_ value: CoolantScale?) {
        guard let value else { return }
        do { try commit(value); dismiss() } catch { saveFailed = true }
    }
}

private extension CoolantTint {
    var name: String {
        switch self {
        case .indigo: "Индиго"
        case .blue: "Голубой"
        case .teal: "Бирюзовый"
        case .green: "Зелёный"
        case .turquoise: "Мятный"
        case .amber: "Янтарный"
        case .orange: "Оранжевый"
        case .red: "Красный"
        case .pink: "Розовый"
        case .violet: "Фиолетовый"
        }
    }
}
