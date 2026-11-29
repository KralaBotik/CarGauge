import Foundation

/// Limits chart detail while preserving extrema and the source segment of each
/// retained observation. A bucket never manufactures a point.
struct TripPlotReduction {
    let bucketWidth: Double?
    private var retained: [TripPlot.Point] = []
    private var buckets: [Int: Bucket] = [:]

    init(bucketWidth: Double?) { self.bucketWidth = bucketWidth }

    var points: [TripPlot.Point] { retained + buckets.keys.sorted().flatMap { buckets[$0]?.points ?? [] } }

    mutating func add(_ point: TripPlot.Point) {
        guard let bucketWidth, bucketWidth > 0 else { retained.append(point); return }
        guard point.time.isFinite, point.value.isFinite else { return }
        let key = Int(min(240, max(0, point.time / bucketWidth)))
        if var bucket = buckets[key] {
            if point.time < bucket.first.time { bucket.first = point }
            if point.time > bucket.last.time { bucket.last = point }
            if point.value < bucket.min.value { bucket.min = point }
            if point.value > bucket.max.value { bucket.max = point }
            buckets[key] = bucket
        } else {
            buckets[key] = Bucket(first: point, last: point, min: point, max: point)
        }
    }

    private struct Bucket {
        var first: TripPlot.Point
        var last: TripPlot.Point
        var min: TripPlot.Point
        var max: TripPlot.Point

        var points: [TripPlot.Point] {
            var seen = Set<Int64>()
            return [first, min, max, last].sorted { ($0.time, $0.id) < ($1.time, $1.id) }
                .filter { seen.insert($0.id).inserted }
        }
    }
}
