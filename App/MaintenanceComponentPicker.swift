import CarGaugeCore
import SwiftUI

struct MaintenanceComponentField: View {
    @Binding var selection: String
    let components: [MaintenanceComponent]
    let recent: [String]
    @Environment(\.maintenanceFieldFocus) private var focus
    @State private var presented = false

    var body: some View {
        Button {
            focus?.wrappedValue = nil
            presented = true
        } label: {
            LabeledContent("Компонент", value: components.first { $0.id == selection }?.title ?? "Выбрать")
                .contentShape(Rectangle())
                .frame(minHeight: 44)
        }
        .accessibilityIdentifier("maintenance-work-component")
        .sheet(isPresented: $presented) {
            MaintenanceComponentPicker(components: components, recent: recent, current: selection) {
                selection = $0
            }
        }
    }
}

private struct MaintenanceComponentPicker: View {
    let components: [MaintenanceComponent]
    let recent: [String]
    let current: String
    let select: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    private let popular = ["engine-oil", "oil-filter", "air-filter", "front-pads", "coolant", "cabin-filter"]

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var matching: [MaintenanceComponent] {
        guard !query.isEmpty else { return components }
        return components.filter {
            $0.title.localizedStandardContains(query)
                || $0.category.title.localizedStandardContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if query.isEmpty {
                    componentSection("Недавние", components: recent.compactMap(component))
                    componentSection("Популярные расходники", components: popular.filter { !recent.contains($0) }.compactMap(component))
                }
                if matching.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .accessibilityIdentifier("component-no-results")
                } else {
                    ForEach(MaintenanceCategory.allCases) { category in
                        componentSection(category.title, components: matching.filter { $0.category == category })
                    }
                }
            }
            .accessibilityIdentifier("maintenance-components-list")
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Название или категория")
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Компонент")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                        .accessibilityIdentifier("close-maintenance-components")
                }
            }
        }
    }

    private func component(_ id: String) -> MaintenanceComponent? { components.first { $0.id == id } }

    @ViewBuilder private func componentSection(_ title: String, components: [MaintenanceComponent]) -> some View {
        if !components.isEmpty {
            Section(title) {
                ForEach(components) { item in
                    Button {
                        select(item.id)
                        dismiss()
                    } label: {
                        HStack {
                            Text(item.title)
                                .foregroundStyle(.primary)
                            Spacer()
                            if item.id == current {
                                Image(systemName: "checkmark").accessibilityHidden(true)
                            }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("component-" + item.id)
                    .accessibilityAddTraits(item.id == current ? .isSelected : [])
                }
            }
        }
    }
}
