import CSQLite
import Foundation

extension OperatingReport {
    /// Caller supplies a read-only snapshot on a background connection.
    static func read(_ db: DriveSQL, period: OperatingPeriod, now: Date = .now,
                     calendar: Calendar = .current) throws -> OperatingReport {
        let prices = try prices(db)
        var dated: [(Date, MaintenanceFill)] = []
        let current = OperatingAccumulator()
        let previous = OperatingAccumulator()
        var unassigned = 0
        let decoder = JSONDecoder()
        try db.query("SELECT payload FROM maintenance_entry WHERE kind='fuel' ORDER BY utc,id") { row in
            try Task.checkCancellation()
            guard let data = DriveSQL.data(row, 0), let fill = try? decoder.decode(MaintenanceFill.self, from: data),
                  fill.litres.isFinite, fill.litres > 0 else {
                unassigned += 1
                return
            }
            guard fill.date.certainty == .exact, let date = fill.date.value, date.timeIntervalSince1970.isFinite else {
                unassigned += 1
                if period == .all { current.totals.receipt(fill) }
                return
            }
            if date <= now { dated.append((date, fill)) }
        }

        let first = try db.scalar("SELECT MIN(started_utc) FROM trip WHERE started_utc <= ?", [.time(now)])
        let earliest = [first.map(Date.init(timeIntervalSince1970:)), dated.map(\.0).min()].compactMap { $0 }.min()
        let (range, prior) = try period.windows(now: now, calendar: calendar, earliest: earliest)
        let unit: Calendar.Component = switch period {
        case .today: .hour
        case .week, .month: .day
        case .year: .month
        case .all, .custom:
            switch (range?.duration ?? 0) / 86_400 {
            case ...1: .hour
            case ...90: .day
            case ...3660: .month
            default: .year
            }
        }

        var buckets: [(Date, OperatingAccumulator)] = []
        var slices: [OperatingSlice] = []
        let ordered = Array(prices.reversed())
        if let prior {
            OperatingSlice.append(prior, prices: ordered, overall: previous, to: &slices)
        }
        if let range {
            var date = range.start
            while date < range.end {
                try Task.checkCancellation()
                guard let interval = calendar.dateInterval(of: unit, for: date), interval.end > date else {
                    throw OperatingError.period
                }
                let bucket = OperatingAccumulator()
                buckets.append((interval.start, bucket))
                let end = min(interval.end, range.end)
                OperatingSlice.append(DateInterval(start: date, end: end), prices: ordered,
                                      overall: current, bucket: bucket, to: &slices)
                date = end
            }
            try stream(db, slices: slices)
        }

        for (date, fill) in dated {
            let time = date.timeIntervalSince1970
            let i = slices.partitionIndex { $0.end <= time }
            if i < slices.count && slices[i].start <= time { slices[i].apply { $0.receipt(fill) } }
        }
        let series = buckets.compactMap { date, bucket -> OperatingBucket? in
            guard bucket.totals.trips > 0 || bucket.totals.refuels > 0 else { return nil }
            return OperatingBucket(date: date, totals: bucket.totals)
        }
        return OperatingReport(current: current.totals, previous: prior == nil ? nil : previous.totals,
                               range: range, previousRange: prior, granularity: unit, series: series,
                               prices: prices, unassignedFills: unassigned)
    }

    /// The same intervals and price timeline as the calendar view. A trip
    /// with a clock change has no trustworthy calendar price assignment.
    static func trip(_ db: DriveSQL, id: Int64) throws -> OperatingTotals {
        let result = OperatingAccumulator()
        var slices: [OperatingSlice] = []
        OperatingSlice.append(DateInterval(start: .distantPast, end: .distantFuture),
                              prices: try prices(db).reversed(), overall: result, to: &slices)
        try stream(db, slices: slices, id: id)
        return result.totals
    }

    private static func stream(_ db: DriveSQL, slices: [OperatingSlice], id: Int64? = nil) throws {
        guard let low = slices.first?.start, let high = slices.last?.end else { return }
        let scope = id == nil ? "started_utc < ? AND (last_utc >= ? OR started_utc >= ?)" : "t.id=?"
        let bindings: [DriveSQL.Value] = id.map { [.integer($0)] } ?? [.real(high), .real(low), .real(low)]
        try db.query("""
            SELECT id,started_utc,last_utc,engine_start_utc,
                   EXISTS(SELECT 1 FROM event e WHERE e.trip_id=t.id AND e.kind='wall_clock_change')
            FROM trip t WHERE \(scope)
            """, bindings) { row in
            try Task.checkCancellation()
            let tripID = sqlite3_column_int64(row, 0)
            let origin = sqlite3_column_double(row, 1)
            let end = sqlite3_column_double(row, 2)
            let late = DriveSQL.number(row, 3).map { $0 < origin && origin - $0 < 65_535 } ?? false
            var i = slices.partitionIndex { $0.end <= origin }
            guard i < slices.count else { return }
            if end < origin || sqlite3_column_int(row, 4) != 0 {
                if slices[i].start <= origin { slices[i].overall.totals.clockChanges += 1 }
                return
            }
            var last: OperatingFrame?
            try db.query("""
                SELECT elapsed,rpm,speed,rate,calibration,fuel_valid_for,fuel_method=?,observed,km,litres,discontinuous
                FROM frame WHERE trip_id=? ORDER BY elapsed
                """, [.text(FuelRate.method), .integer(tripID)]) { row in
                try Task.checkCancellation()
                guard i < slices.count else { return }
                let next = OperatingFrame(row)
                defer { last = next }
                if let last {
                    while i < slices.count {
                        let slice = slices[i]
                        // Operate in relative monotonic seconds, only positioning
                        // calendar and price boundaries with the trip reference.
                        let from = max(last.tick, slice.start - origin)
                        let to = min(next.tick, slice.end - origin)
                        if from < to {
                            let part = next.portion(after: last, from: from, to: to)
                            slice.apply {
                                $0.register(id: tripID, late: late)
                                $0.add(part, price: slice.price)
                            }
                        }
                        if next.tick < slice.end - origin { break }
                        i += 1
                    }
                }
                if i < slices.count, next.tick >= slices[i].start - origin, next.tick < slices[i].end - origin {
                    slices[i].apply { $0.register(id: tripID, late: late, speed: next.speed) }
                }
            }
        }
    }
}

// Created per read, held within a synchronous SQLite transaction, never shared.
private final class OperatingAccumulator {
    var totals = OperatingTotals()
}

private struct OperatingSlice {
    let start: Double
    let end: Double
    let price: Double?
    let overall: OperatingAccumulator
    let bucket: OperatingAccumulator?

    func apply(_ update: (inout OperatingTotals) -> Void) {
        update(&overall.totals)
        if let bucket { update(&bucket.totals) }
    }

    static func append(_ range: DateInterval, prices: [OperatingPrice], overall: OperatingAccumulator,
                       bucket: OperatingAccumulator? = nil, to slices: inout [Self]) {
        var index = prices.partitionIndex { $0.effective <= range.start }
        var start = range.start
        while start < range.end {
            let end = index < prices.count ? min(range.end, prices[index].effective) : range.end
            slices.append(Self(start: start.timeIntervalSince1970, end: end.timeIntervalSince1970,
                               price: index > 0 ? prices[index - 1].rubles : nil,
                               overall: overall, bucket: bucket))
            start = end
            index += 1
        }
    }
}

private extension Array {
    func partitionIndex(_ before: (Element) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let mid = low + (high - low) / 2
            if before(self[mid]) { low = mid + 1 } else { high = mid }
        }
        return low
    }
}

private struct OperatingFrame {
    let tick: Double
    let running: Bool
    let speed: Double?
    let rate: Double?
    let calibration: Double?
    let validity: Double?
    let observed: Double
    let km: Double?
    let litres: Double?
    let interrupted: Bool

    init(_ row: OpaquePointer) {
        tick = sqlite3_column_double(row, 0)
        running = sqlite3_column_double(row, 1) > 0
        speed = DriveSQL.number(row, 2).flatMap { (0...255).contains($0) ? $0 : nil }
        rate = sqlite3_column_int(row, 6) == 1 ? DriveSQL.number(row, 3) : nil
        calibration = DriveSQL.number(row, 4)
        validity = DriveSQL.number(row, 5)
        observed = sqlite3_column_double(row, 7)
        km = DriveSQL.number(row, 8)
        litres = DriveSQL.number(row, 9)
        interrupted = sqlite3_column_int(row, 10) != 0
    }

    func portion(after previous: Self, from: Double, to: Double) -> OperatingInterval {
        let dt = tick - previous.tick
        var part = OperatingInterval(seconds: to - from)
        guard !interrupted, dt > 0, dt <= TripInterval.maximumGap else {
            part.gap = true
            return part
        }
        guard previous.running, running, observed > 0, abs(observed - dt) < 0.00001 else { return part }
        part.running = true

        // Split only an existing integral at a calendar or price boundary.
        // The trapezoid used by TripInterval is linear between these endpoints.
        func portion(_ total: Double?, _ a: Double, _ b: Double) -> Double? {
            guard let total, total.isFinite, total >= 0, a.isFinite, b.isFinite,
                  abs((a + b) * dt / 7200 - total) <= 1e-8 else { return nil }
            if from == previous.tick, to == tick { return total }
            let left = (from - previous.tick) / dt
            let right = (to - previous.tick) / dt
            return ((a * (1 - left) + b * left) + (a * (1 - right) + b * right)) * (to - from) / 7200
        }

        if let a = previous.speed, let b = speed, let distance = portion(km, a, b) {
            part.km = distance
            part.idle = a == 0 && b == 0
            part.moving = a > 0 && b > 0
        }
        if let a = previous.rate, let b = rate, a > 0, b > 0,
           let calibration, calibration.isFinite, calibration > 0, calibration == previous.calibration,
           validity.map({ $0.isFinite && $0 >= 0 }) ?? true,
           previous.validity.map({ $0 + 1e-8 >= dt }) ?? true {
            part.litres = portion(litres, a, b)
        }
        return part
    }
}
