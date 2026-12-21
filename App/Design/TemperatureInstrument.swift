import CarGaugeCore
import SwiftUI

struct TemperatureInstrument: View {
    @Environment(\.gaugePalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .largeTitle) private var digitSize: CGFloat = 86
    @ScaledMetric(relativeTo: .title) private var digitalDigitSize: CGFloat = 58
    let value: Double?
    let thresholds: ThermalThresholds
    let alert: ThermalLevel
    let badge: CoolantBadge?
    var compact = false
    @Environment(\.colorScheme) private var scheme

    private var visible: CoolantBadge? {
        CoolantBadge.resolve(badge, temperature: value.flatMap { Int(exactly: $0) }, alert: alert)
    }

    private var ink: Color { visible?.tint.color(scheme) ?? palette.muted }

    var body: some View {
        if compact {
            VStack(alignment: .leading, spacing: GaugeSpacing.xsmall) {
                if let value, let visible {
                    HStack {
                        CoolantNumber(temperature: Int(value), size: 26, emoji: visible.emoji)
                        Text("Температура ОЖ").font(.subheadline)
                    }
                    .foregroundStyle(ink)
                } else {
                    Text("Температура ОЖ  —").font(.headline)
                }
                caption
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("readings-coolant")
        } else if typeSize >= .xxLarge {
            VStack(alignment: .leading, spacing: GaugeSpacing.small) {
                readout
                caption
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, GaugeSpacing.small)
        } else {
            VStack(spacing: 0) {
                ZStack(alignment: .bottom) {
                    ThermalDial(value: value, thresholds: thresholds, marker: ink)
                        .frame(height: 222)
                        .accessibilityHidden(true)
                    VStack(spacing: 0) { readout }
                        .frame(maxWidth: 236)
                        .padding(.horizontal, 44)
                        .padding(.bottom, 7)
                }
                caption.padding(.horizontal, 10)
            }
            .multilineTextAlignment(.center)
        }
    }

    private var caption: some View {
        let title = visible?.title ?? "Нет свежих данных"
        let identifier = visible == nil || alert == .normal ? "temperature-state"
            : alert == .critical ? "overheat-critical" : "overheat-warning"
        return Text(verbatim: title)
            .font(.headline).foregroundStyle(ink)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(identifier)
    }

    @ViewBuilder private var readout: some View {
        Text(typeSize.isAccessibilitySize ? "Температура ОЖ" : "Охлаждающая жидкость")
            .font(.subheadline.weight(.medium)).foregroundStyle(palette.muted)
            .accessibilityLabel("Температура охлаждающей жидкости")
            .accessibilityAddTraits(.isHeader)
        let size = typeSize >= .xxLarge ? digitalDigitSize : min(digitSize, 88)
        let number = value.flatMap { Int(exactly: $0) }.map { String($0) } ?? "—"
        let digit = Text(verbatim: number.replacingOccurrences(of: "-", with: "−"))
            .font(.system(size: size, weight: .semibold)).monospacedDigit().tracking(-3)
        let unit = Text("°C").font(.title2.weight(.medium))
        HStack(spacing: 10) {
            if let visible {
                Text(verbatim: visible.emoji).font(.system(size: min(45, size * 0.53)))
                    .fixedSize().accessibilityHidden(true)
            }
            let reading: LocalizedStringKey = visible == nil ? "\(digit)" : "\(digit) \(unit)"
            Text(reading)
                .foregroundStyle(ink)
                .lineLimit(1).minimumScaleFactor(0.44)
                .accessibilityLabel(Text(verbatim: visible == nil ? "Нет свежих данных" : "\(number) градусов Цельсия"))
                .accessibilityIdentifier("coolant-value")
        }
    }
}

private struct ThermalDial: View {
    @Environment(\.gaugePalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: Double?
    let thresholds: ThermalThresholds
    let marker: Color

    private let lower = -40.0
    private var upper: Double { Double(max(130, thresholds.critical + 12)) }

    private func fraction(_ value: Double) -> Double {
        min(1, max(0, (value - lower) / (upper - lower)))
    }

    var body: some View {
        let operating = fraction(Double(thresholds.operating))
        let warning = fraction(Double(thresholds.warning))
        let critical = fraction(Double(thresholds.critical))
        Canvas { context, size in
            let dial = DialGeometry(size: size)
            let bands: [(Double, Double, Color)] = [
                (0, operating, palette.warming),
                (operating, warning, palette.operating),
                (warning, critical, palette.warning),
                (critical, 1, palette.critical),
            ]
            for (start, end, tone) in bands {
                let gap = 0.003
                context.stroke(dial.arc(from: start + gap, to: end - gap),
                               with: .color(value == nil ? palette.line : tone.opacity(0.55)),
                               style: StrokeStyle(lineWidth: 5, lineCap: .butt))
            }

            for tick in 0...34 {
                let major = tick.isMultiple(of: 4) || tick == 34
                let position = Double(tick) / 34
                var mark = Path()
                mark.move(to: dial.point(at: position, inset: 9))
                mark.addLine(to: dial.point(at: position, inset: major ? 20 : 14))
                context.stroke(mark, with: .color(major ? palette.muted : palette.line),
                               style: StrokeStyle(lineWidth: 1, lineCap: .round))
            }
        }
        .overlay {
            if let value {
                let position = fraction(value)
                marker
                    .mask {
                        DialMarker(position: position)
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.26), value: position)
                    }
            }
        }
        .overlay(alignment: .bottom) {
            if value != nil {
                HStack {
                    Text("\(Int(lower))°")
                    Spacer()
                    Text("\(Int(upper))°")
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(palette.muted)
                .padding(.horizontal, 6)
                .padding(.bottom, 1)
                .environment(\.layoutDirection, .leftToRight)
            }
        }
    }
}

private struct DialGeometry {
    let size: CGSize
    var radius: CGFloat { min(size.width / 2 - 16, size.height - 73) }

    func point(at fraction: Double, inset: CGFloat = 0) -> CGPoint {
        let angle = (-195 + fraction * 210) * Double.pi / 180
        let distance = max(0, radius - inset)
        return CGPoint(x: size.width / 2 + cos(angle) * distance,
                       y: size.height - 65 + sin(angle) * distance)
    }

    func arc(from start: Double, to end: Double) -> Path {
        var path = Path()
        path.move(to: point(at: start))
        for step in 1...40 {
            path.addLine(to: point(at: start + (end - start) * Double(step) / 40))
        }
        return path
    }
}

private struct DialMarker: Shape {
    var position: Double

    var animatableData: Double {
        get { position }
        set { position = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let point = DialGeometry(size: rect.size).point(at: position)
        return Path(ellipseIn: CGRect(x: point.x - 5.5, y: point.y - 5.5, width: 11, height: 11))
    }
}
