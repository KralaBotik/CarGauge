import Foundation

/// Per-trip medians get one vote irrespective of trip duration and polling cadence.
struct PassportSample {
    let id: Int64
    let date: Date
    let value: Double
    let count: Int
    let excluded: Bool
}

struct PassportKey: Hashable, Sendable {
    let metric: PassportMetric
    let mode: String
    let referenceLoad: String
    var calibration: Double? = nil

    var id: String {
        [metric.rawValue, mode, referenceLoad, calibration.map { String($0.bitPattern) } ?? ""].joined(separator: "|")
    }

    func context(calibrationNumber: Int?) -> String {
        var labels = [mode, referenceLoad]
        if let calibrationNumber { labels.append("калибровка №\(calibrationNumber)") }
        return labels.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

extension PassportSeries {
    /// Freeze the first robust reference. Failed seed candidates slide by one
    /// eligible trip. Subsequent excursions never move the reference.
    static func analyze(_ samples: [PassportSample], key: PassportKey, now: Date,
                        calibrationNumber: Int? = nil) -> Self {
        let metric = key.metric
        var baseline: [Double] = []
        var anchor: Double?
        var width = metric.deadband
        var points: [PassportPoint] = []
        var state = PassportState.learning
        var direction = 0
        var consecutive = 0
        var returning = 0
        var deviation = false
        var lastDirection = 0
        var gradual = false
        var recent: [Double] = []
        var lastDate: Date?
        var rechecking = false
        let evidenceLifetime = 30.0 * 86_400

        for sample in samples {
            if let lastDate, sample.date.timeIntervalSince(lastDate) > evidenceLifetime {
                if anchor == nil { baseline.removeAll() }
                if deviation { rechecking = true }
                recent.removeAll()
                consecutive = 0
                returning = 0
            }
            if !sample.excluded { lastDate = sample.date }
            if sample.excluded {
                recent.removeAll()
                consecutive = 0
                returning = 0
            } else if let center = anchor {
                if !metric.descriptive {
                    recent.append(sample.value)
                    if recent.count > 5 { recent.removeFirst() }
                    let offset = sample.value - center
                    let side = offset > 0 ? 1 : -1
                    if abs(offset) > width {
                        consecutive = side == direction ? consecutive + 1 : 1
                        direction = side
                        returning = 0
                    } else {
                        consecutive = 0
                        returning = abs(offset) <= 0.75 * width ? returning + 1 : 0
                    }
                    // Four consecutive increments, beyond the deadband now.
                    let drift = recent.count == 5 && abs(offset) > width
                        && abs(sample.value - recent[0]) > width
                        && zip(recent, recent.dropFirst()).allSatisfy { ($1 - $0) * Double(side) > 0 }
                    if consecutive >= 3 || drift {
                        if !deviation || lastDirection != side { gradual = drift }
                        deviation = true
                        rechecking = false
                        lastDirection = side
                    }
                    if deviation && returning >= 2 {
                        state = .recovered
                        deviation = false
                        rechecking = false
                        gradual = false
                    } else if rechecking {
                        state = .inactive
                    } else if deviation {
                        state = .deviation
                    } else {
                        state = consecutive > 0 ? .watch : .reference
                    }
                } else {
                    state = .watch
                }
            } else {
                baseline.append(sample.value)
                if baseline.count > 5 { baseline.removeFirst() }
                if baseline.count == 5, let median = MonitoringBaseline.median(baseline) {
                    let deviations = baseline.map { abs($0 - median) }
                    let mad = MonitoringBaseline.median(deviations) ?? .infinity
                    let band = max(metric.deadband, 3 * mad)
                    if band <= 3 * metric.deadband, deviations.filter({ $0 <= band }).count >= 4 {
                        anchor = median
                        width = band
                        // The robust seed may contain one outlier. If it is
                        // today's trip, keep it as the first excursion.
                        if !metric.descriptive, abs(sample.value - median) > width {
                            direction = sample.value > median ? 1 : -1
                            consecutive = 1
                            recent = [sample.value]
                            state = .watch
                        } else {
                            state = metric.descriptive ? .watch : .reference
                        }
                    }
                }
            }
            points.append(PassportPoint(id: sample.id, date: sample.date, value: sample.value, count: sample.count,
                                        state: sample.excluded ? .watch : state, excluded: sample.excluded))
        }

        let stale = lastDate.map { now.timeIntervalSince($0) > evidenceLifetime } ?? false
        if stale { state = .inactive }
        // Keep the issue latched, but never explain a new excursion with
        // the sign of the preceding one or use it for cross-series links.
        let pendingReversal = deviation && direction != lastDirection
        let detail: String
        switch state {
        case .inactive:
            detail = stale ? "Больше 30 дней нет сопоставимых поездок. В истории сохранён прежний вывод."
                : "После долгого перерыва проверяем прежнее отклонение. Возврат в диапазон пока не подтверждён."
        case .learning:
            detail = "Для ориентира нужны пять сопоставимых поездок с устойчивыми значениями без отмеченных проблем."
        case .reference:
            detail = "Последнее сравнение с личной историей в пределах разброса. По нему нельзя судить об исправности."
        case .watch:
            detail = metric.descriptive ? "Только для сравнения. Эти наблюдения не формируют предупреждений."
                : "Отдельные значения вышли за обычные границы. Ждём повторения в том же режиме."
        case .deviation where pendingReversal:
            detail = "Направление изменилось. Ждём подтверждения в сопоставимых поездках."
        case .deviation:
            let side = lastDirection > 0 ? "выше" : "ниже"
            let evidence = gradual ? "Постепенный сдвиг за пять поездок" : "Три и более поездки подряд"
            let pending = returning == 1 ? " Один замер вернулся в диапазон. Нужна ещё одна поездка." : ""
            detail = "\(evidence) — значения \(side) личного диапазона.\(pending)"
        case .recovered:
            detail = "В двух сопоставимых поездках подряд значения вернулись к прежнему уровню."
        }
        let caution = points.last?.excluded == true
            ? " Последняя поездка исключена из сравнения. Показан предыдущий вывод." : ""
        let trends = [7, 30, 90].map { days in
            let start = now.addingTimeInterval(-Double(days) * 86_400)
            let previousStart = start.addingTimeInterval(-Double(days) * 86_400)
            var current: [Double] = []
            var prior: [Double] = []
            for item in samples.reversed() {
                if item.date <= previousStart { break }
                if item.excluded || item.date > now { continue }
                if item.date > start { current.append(item.value) }
                else { prior.append(item.value) }
            }
            return PassportTrend(id: days, current: current.count >= 2 ? MonitoringBaseline.median(current) : nil,
                                 previous: prior.count >= 2 ? MonitoringBaseline.median(prior) : nil,
                                 count: current.count, previousCount: prior.count)
        }
        return Self(id: key.id, metric: metric, context: key.context(calibrationNumber: calibrationNumber),
                    state: state, center: anchor,
                    lower: anchor.map { $0 - width }, upper: anchor.map { $0 + width },
                    points: points, trends: trends, related: [], explanation: detail + caution,
                    recommendation: metric.note, observationOnly: metric.descriptive, pendingReversal: pendingReversal)
    }

    static func ordered(_ results: [PassportKey: [PassportSample]], now: Date) throws -> [Self] {
        let priorities: [PassportState: Int] = [.deviation: 0, .recovered: 1, .watch: 2, .reference: 3, .learning: 4, .inactive: 6]
        // Number distinct factors in order of first observation. This
        // distinguishes even very close factors without false decimal precision.
        var firstSeen: [Double: Date] = [:]
        for (key, samples) in results {
            guard let factor = key.calibration, let first = samples.first else { continue }
            firstSeen[factor] = min(firstSeen[factor] ?? .distantFuture, first.date)
        }
        let ordered = firstSeen.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value < $1.value
        }
        var labels: [Double: Int] = [:]
        if ordered.count > 1 {
            for (index, entry) in ordered.enumerated() { labels[entry.key] = index + 1 }
        }
        var series: [Self] = []
        for (key, samples) in results {
            try Task.checkCancellation()
            series.append(analyze(samples, key: key, now: now, calibrationNumber: key.calibration.flatMap { labels[$0] }))
        }
        series.sort {
            let priority0 = $0.observationOnly && $0.state != .inactive ? 5 : priorities[$0.state, default: 6]
            let priority1 = $1.observationOnly && $1.state != .inactive ? 5 : priorities[$1.state, default: 6]
            if priority0 != priority1 { return priority0 < priority1 }
            let a = $0.points.last?.date ?? .distantPast
            let b = $1.points.last?.date ?? .distantPast
            if a != b { return a > b }
            if $0.points.count != $1.points.count { return $0.points.count > $1.points.count }
            return $0.id < $1.id
        }
        // Only associate departures in the same regime and same trips.
        let deviations = series.indices.filter { series[$0].state == .deviation }
        // A latched deviation may already have returned inside the band.
        // Match actual excursions, never two coincident recovery observations.
        let recent = deviations.map { i -> Set<Int64> in
            let s = series[i]
            guard !s.pendingReversal, let lower = s.lower, let upper = s.upper else { return [] }
            var trips = Set<Int64>()
            var side: Bool?
            for point in s.points.suffix(4).reversed() {
                guard !point.excluded, point.date > now - 30 * 86_400,
                      point.state == .watch || point.state == .deviation,
                      point.value > upper || point.value < lower else { break }
                let above = point.value > upper
                if let side, side != above { break }
                side = above
                trips.insert(point.id)
            }
            return trips
        }
        for (offset, i) in deviations.enumerated() {
            try Task.checkCancellation()
            var titles = Set<String>()
            for (otherOffset, j) in deviations.enumerated()
                where series[j].metric != series[i].metric && series[j].context == series[i].context
                    && recent[offset].intersection(recent[otherOffset]).count >= 2 {
                titles.insert(series[j].metric.title)
            }
            series[i].related = titles.sorted()
        }
        return series
    }
}
