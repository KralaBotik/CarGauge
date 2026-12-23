import SwiftUI

enum GaugeMainSection: String, CaseIterable {
    case instruments, history, totals, passport

    var title: String {
        switch self {
        case .instruments: "Приборы"
        case .history: "Поездки"
        case .totals: "Итоги"
        case .passport: "Паспорт"
        }
    }

    var symbol: String {
        switch self {
        case .instruments: "thermometer.medium"
        case .history: "car"
        case .totals: "chart.bar"
        case .passport: "waveform.path.ecg"
        }
    }
}

struct GaugeNavigationBar: View {
    @Environment(\.gaugePalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    let selection: GaugeMainSection
    let select: (GaugeMainSection) -> Void
    let inSettings: Bool
    let openSettings: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            GaugeRule()
            HStack(spacing: GaugeSpacing.xsmall) {
                ForEach(GaugeMainSection.allCases, id: \.self) { section in
                    sectionButton(section)
                }
                Divider().frame(height: 26).accessibilityHidden(true)
                Button(action: openSettings) {
                    Image(systemName: "gearshape").font(.system(size: 20, weight: .medium))
                        .frame(width: 46, height: 48)
                        .contentShape(Rectangle())
                        .foregroundStyle(inSettings ? palette.accent : palette.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Настройки")
                .accessibilityAddTraits(inSettings ? .isSelected : [])
                .accessibilityIdentifier("settings-nav")
            }
            .padding(.horizontal, GaugeSpacing.small)
            .padding(.vertical, GaugeSpacing.xsmall)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .background(palette.canvas, ignoresSafeAreaEdges: .bottom)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Основная навигация")
    }

    private func sectionButton(_ section: GaugeMainSection) -> some View {
        let selected = !inSettings && section == selection
        return Button {
            select(section)
        } label: {
            VStack(spacing: 3) {
                Image(systemName: section.symbol)
                    .font(.system(size: typeSize.isAccessibilitySize ? 22 : 18, weight: .medium))
                Text(section.title).font(.caption2.weight(.semibold))
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .lineLimit(1).minimumScaleFactor(0.78)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())
            .foregroundStyle(selected ? palette.accent : palette.muted)
            .background(selected ? palette.panel : .clear, in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(section.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("\(section.rawValue)-nav")
    }
}
