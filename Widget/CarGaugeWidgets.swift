import ActivityKit
import CarGaugeCore
import SwiftUI
import WidgetKit

@main struct CarGaugeWidgets: WidgetBundle {
    var body: some Widget {
        CoolantWidget()
        CoolantLiveActivity()
        StartMonitoringControl()
    }
}

private struct CoolantEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
    let containerIsAvailable: Bool

    var current: WidgetSnapshot? {
        guard var result = snapshot, result.isCurrent(at: date) else { return nil }
        if result.outside?.fresh(at: date) != true { result.outside = nil }
        return result
    }
}

private struct CoolantProvider: TimelineProvider {
    func placeholder(in context: Context) -> CoolantEntry {
        CoolantEntry(date: .now, snapshot: nil, containerIsAvailable: true)
    }

    func getSnapshot(in context: Context, completion: @escaping (CoolantEntry) -> Void) {
        let available = WidgetSnapshotStore.containerIsAvailable
        completion(CoolantEntry(date: .now, snapshot: available ? WidgetSnapshotStore.read() : nil,
                                containerIsAvailable: available))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CoolantEntry>) -> Void) {
        let now = Date()
        let available = WidgetSnapshotStore.containerIsAvailable
        let snapshot = available ? WidgetSnapshotStore.read() : nil
        let entry = CoolantEntry(date: now, snapshot: snapshot, containerIsAvailable: available)
        var entries = [entry]
        if let current = entry.current {
            if let end = current.outside?.expires, end > now, end < current.expiration {
                entries.append(CoolantEntry(date: end, snapshot: current, containerIsAvailable: available))
            }
            entries.append(CoolantEntry(date: current.expiration, snapshot: nil, containerIsAvailable: available))
        }
        let nextRequest = now.addingTimeInterval(entry.current == nil ? 15 * 60 : 60)
        completion(Timeline(entries: entries, policy: .after(nextRequest)))
    }
}

private struct CoolantWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "CoolantSnapshot", provider: CoolantProvider()) { entry in
            CoolantWidgetFace(entry: entry)
        }
        .configurationDisplayName("Температура ОЖ")
        .description("Снимок температуры с временем замера.")
        .supportedFamilies([.systemSmall, .accessoryRectangular])
        .containerBackgroundRemovable(true)
    }
}

private struct CoolantWidgetFace: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.showsWidgetContainerBackground) private var showsBackground
    let entry: CoolantEntry

    var body: some View {
        GlanceWidgetInstrument(sample: entry.current, containerIsAvailable: entry.containerIsAvailable,
                               isAccessory: family == .accessoryRectangular,
                               useAppColors: renderingMode == .fullColor && showsBackground)
            .containerBackground(for: .widget) {
                InstrumentPalette(scheme: scheme).surface
            }
    }
}

private struct CoolantLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CarGaugeAttributes.self) { context in
            LiveInstrument(context: context)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    LiveInstrument(context: context, isIsland: true)
                }
            } compactLeading: {
                if context.attributes.source == .simulator {
                    Text("Тест").font(.caption2).accessibilityLabel("Тестовые данные")
                } else {
                    TimelineView(.explicit(context.state.redrawDates(from: .now))) { clock in
                        if let badge = context.state.visibleBadge(at: clock.date, systemIsStale: context.isStale) {
                            Text(verbatim: badge.emoji).accessibilityLabel(Text(verbatim: badge.title))
                        } else {
                            Image(systemName: "clock").accessibilityLabel("Нет свежих данных")
                        }
                    }
                }
            } compactTrailing: {
                TimelineView(.explicit(context.state.redrawDates(from: .now))) { clock in
                    compactTemperature(context, at: clock.date)
                }
            } minimal: {
                if context.attributes.source == .simulator {
                    Image(systemName: "testtube.2").accessibilityLabel("Тестовые данные")
                } else {
                    TimelineView(.explicit(context.state.redrawDates(from: .now))) { clock in
                        compactTemperature(context, at: clock.date)
                    }
                }
            }
        }
        .supplementalActivityFamilies([.small])
    }

    private func compactTemperature(_ context: ActivityViewContext<CarGaugeAttributes>, at date: Date) -> some View {
        let temperature = context.state.temperature(at: date, systemIsStale: context.isStale)
        let badge = context.state.visibleBadge(at: date, systemIsStale: context.isStale)
        let label = temperature.map { "\($0) °C, \(badge?.title ?? "Температура ОЖ")" }
        return Text(temperature.map { "\($0)°" } ?? "—")
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.55)
            .foregroundStyle(badge?.tint.color(.dark) ?? Color.white)
            .accessibilityLabel(label ?? "Нет свежих данных")
    }
}

private struct LiveInstrument: View {
    @Environment(\.activityFamily) private var family
    @Environment(\.colorScheme) private var scheme
    let context: ActivityViewContext<CarGaugeAttributes>
    var isIsland = false

    var body: some View {
        let palette = InstrumentPalette(scheme: scheme)
        let instrument = GlanceActivityInstrument(state: context.state, source: context.attributes.source,
                                                  isStale: context.isStale, isSmall: family == .small,
                                                  isIsland: isIsland)
        if isIsland {
            instrument
        } else {
            instrument
                .activityBackgroundTint(family == .small ? nil : palette.surface)
                .activitySystemActionForegroundColor(family == .small ? nil : palette.reading)
        }
    }
}
