import Foundation

/// A display-only projection. Keep raw samples for inspection, not for rendering every line.
public struct TripChartSeries: Sendable {
    private let samples: [TripPlot.Point]
    public let line: [TripPlot.Point]
    public let singletons: Set<Int64>
    public let domain: ClosedRange<Double>
    public let breaks: Int
    public let peak: Double

    public init(_ points: [TripPlot.Point], coolant: Bool) {
        samples = points
        var reduced: [TripPlot.Point] = []
        var isolated = Set<Int64>()
        var segments = 0
        // Preserve peaks and dips in each bucket and both boundaries of every gap.
        let stride = max(1, (points.count + 239) / 240)
        var i = 0
        while i < points.count {
            let start = i
            var low = i, high = i
            let first = i == 0 || points[i - 1].segment != points[i].segment
            if first { segments += 1 }
            while i < min(start + stride, points.count), points[i].segment == points[start].segment {
                if points[i].value < points[low].value { low = i }
                if points[i].value >= points[high].value { high = i }
                i += 1
            }
            let last = i == points.count || points[i].segment != points[start].segment
            if first && last && i - start == 1 { isolated.insert(points[start].id) }
            if first && start < min(low, high) { reduced.append(points[start]) }
            reduced.append(points[min(low, high)])
            if high != low { reduced.append(points[max(low, high)]) }
            if last && i - 1 > max(low, high) { reduced.append(points[i - 1]) }
        }
        line = reduced
        singletons = isolated
        breaks = max(0, segments - 1)
        let minimum = reduced.lazy.map(\.value).min() ?? 0
        let maximum = reduced.lazy.map(\.value).max() ?? 0
        peak = maximum
        if coolant {
            // At least 20 °C of context, even when the signal oscillates by 1 °C.
            let midpoint = (minimum + maximum) / 2
            let lower = floor(min(minimum - 2, midpoint - 10) / 5) * 5
            let upper = ceil(max(maximum + 2, midpoint + 10) / 5) * 5
            domain = lower...upper
        } else {
            domain = min(0, minimum * 1.05)...max(1, maximum * 1.05)
        }
    }

    /// The cursor never borrows a reading from the other side of a discontinuity.
    public func measurement(at time: Double, tolerance: Double) -> Double? {
        var lower = 0, upper = samples.count
        while lower < upper {
            let mid = (lower + upper) / 2
            if samples[mid].time < time { lower = mid + 1 } else { upper = mid }
        }
        guard lower < samples.count else { return nil }
        let right = samples[lower]
        if right.time == time { return right.value }
        guard lower > 0 else { return nil }
        let left = samples[lower - 1]
        guard left.segment == right.segment else { return nil }
        let closest = time - left.time <= right.time - time ? left : right
        return abs(closest.time - time) <= tolerance ? closest.value : nil
    }

    public static func timeTicks(seconds: Double, compact: Bool) -> [Double] {
        if seconds < 1 { return [0] }
        if compact || seconds < 3 { return [0, seconds] }
        return [0, floor(seconds / 2), seconds]
    }

    public static func timeLabel(_ seconds: Double) -> String {
        guard let total = Int(exactly: seconds.rounded()), total >= 0 else { return "—" }
        let hour = total / 3600
        let minutes = total / 60 % 60
        let prefix = hour == 0 ? "\(minutes)" : "\(hour):" + String(format: "%02d", minutes)
        return prefix + String(format: ":%02d", total % 60)
    }
}
