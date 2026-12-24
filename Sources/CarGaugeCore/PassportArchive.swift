import CSQLite
import Foundation

extension PassportReport {
    /// Caller supplies an isolated, read-only snapshot. No live actor, live
    /// checkpoint, file, network, or in-memory fallback for missing telemetry.
    static func read(_ db: DriveSQL, now: Date, cache: PassportCache? = nil) throws -> Self {
        var samples: [PassportKey: [PassportSample]] = [:]
        let issues = try PassportIssues(db)
        var codes: [String] = []
        try db.query("SELECT DISTINCT code FROM dtc_finding WHERE absent_utc IS NULL ORDER BY code") { row in
            if let code = DriveSQL.string(row, 0) { codes.append(code) }
        }
        var count = 0
        var omitted = 0
        try db.query("""
            WITH records AS (
                SELECT t.id, t.started_utc, t.last_utc, t.finish, t.owner, t.engine_start_utc,
                       EXISTS(SELECT 1 FROM event e WHERE e.trip_id=t.id AND kind='wall_clock_change') AS clock_change
                FROM trip t WHERE started_utc <= ?
            ), sequenced AS (
                SELECT *, LEAD(CASE WHEN clock_change=0 AND engine_start_utc <= started_utc
                                    THEN engine_start_utc END) OVER (ORDER BY id) AS next_start
                FROM records
            )
            SELECT t.id, t.started_utc, t.last_utc, t.finish, t.clock_change,
                   t.owner,(SELECT id FROM frame WHERE trip_id=t.id ORDER BY elapsed DESC LIMIT 1), t.next_start
            FROM sequenced t WHERE finish IS NOT NULL ORDER BY started_utc, id
            """, [.time(now)]) { row in
            try Task.checkCancellation()
            count += 1
            let id = sqlite3_column_int64(row, 0)
            let start = sqlite3_column_double(row, 1)
            let end = sqlite3_column_double(row, 2)
            guard start.isFinite, end.isFinite, start <= end, end <= now.timeIntervalSince1970,
                  sqlite3_column_int(row, 4) == 0 else { omitted += 1; return }
            let key = PassportCache.Key(id: id, owner: DriveSQL.string(row, 5) ?? "", start: start, end: end,
                                        finish: DriveSQL.string(row, 3) ?? "", lastFrame: sqlite3_column_int64(row, 6))
            let aggregate: PassportAggregate
            if let stored = cache?.get(key) {
                aggregate = stored
            } else {
                aggregate = try PassportAggregate(PassportTrip.collect(db, id: id))
                cache?.put(aggregate, key: key)
            }
            // Keep mutable evidence outside the cache. A survey can arrive
            // after its trip and must veto training immediately.
            // Some ECUs vanish before two zero RPM samples. Only admit the last
            // lost-link segment if the very next record independently places
            // a new start after it. Never add time or fuel between the records.
            let separateStart = key.finish == "link_lost" && DriveSQL.number(row, 7).map {
                $0.isFinite && $0 - end > TripInterval.maximumGap
            } == true
            let excluded = issues.intersects(id: id, start: start, end: end) || aggregate.unsafe
                || (key.finish != "engine_stopped" && !separateStart)
            for item in aggregate.points {
                let sample = PassportSample(id: id, date: Date(timeIntervalSince1970: start),
                                            value: item.value, count: item.count, excluded: excluded)
                samples[item.key, default: []].append(sample)
            }
            if excluded || aggregate.points.isEmpty { omitted += 1 }
        }
        return try Self(series: PassportSeries.ordered(samples, now: now), tripCount: count,
                        excludedTrips: omitted, activeCodes: codes)
    }
}

private struct PassportAggregate: Sendable {
    struct Point: Sendable {
        let key: PassportKey
        let value: Double
        let count: Int
    }
    let points: [Point]
    let unsafe: Bool

    init(_ trip: PassportTrip) {
        unsafe = trip.unsafe
        points = trip.buckets.compactMap { key, series in
            guard let value = series.result(for: key.metric) else { return nil }
            return Point(key: key, value: value, count: series.values.count)
        }
    }
}

/// One instance per archive, never global. The recorder never updates a
/// finished trip's frames in place. All access to mutable state is locked.
/// No SQL, sorting of samples, or awaiting other tasks while holding the lock.
final class PassportCache: @unchecked Sendable {
    fileprivate struct Key: Hashable {
        let id: Int64
        let owner: String
        let start: Double
        let end: Double
        let finish: String
        let lastFrame: Int64
    }

    private let lock = NSLock()
    private var entries: [Key: PassportAggregate] = [:]
    private var pointCount = 0
    private var discardedThrough = -Double.infinity
    private let maximumTrips: Int
    private let maximumPoints: Int
    #if DEBUG
    private var hits = 0
    var statistics: (trips: Int, points: Int, hits: Int) {
        lock.withLock { (entries.count, pointCount, hits) }
    }
    #endif

    init(maximumTrips: Int = 2_048, maximumPoints: Int = 16_384) {
        self.maximumTrips = maximumTrips
        self.maximumPoints = maximumPoints
    }

    func removeAll() {
        lock.withLock {
            entries.removeAll()
            pointCount = 0
            discardedThrough = -.infinity
        }
    }

    fileprivate func get(_ key: Key) -> PassportAggregate? {
        lock.withLock {
            let item = entries[key]
            #if DEBUG
            if item != nil { hits += 1 }
            #endif
            return item
        }
    }

    fileprivate func put(_ aggregate: PassportAggregate, key: Key) {
        guard key.owner.utf8.count <= 64, key.finish.utf8.count <= 64, aggregate.points.count <= maximumPoints,
              maximumTrips > 0 else { return }
        lock.withLock {
            // Do not turn a chronological scan of years of history into
            // perpetual eviction of the most recent, frequently read trips.
            guard key.end > discardedThrough, entries[key] == nil else { return }
            entries[key] = aggregate
            pointCount += aggregate.points.count
            while entries.count > maximumTrips || pointCount > maximumPoints {
                guard let oldest = entries.keys.min(by: { $0.end < $1.end }),
                      let item = entries.removeValue(forKey: oldest) else { break }
                pointCount -= item.points.count
                discardedThrough = max(discardedThrough, oldest.end)
            }
        }
    }
}

/// Construct the union of known problem periods. A gap or a missing reply
/// never closes an event. Explicit trip links also cover timestamp drift.
private struct PassportIssues {
    private var ids = Set<Int64>()
    private var periods: [ClosedRange<Double>] = []

    init(_ db: DriveSQL) throws {
        var open: [String: Double] = [:]
        var raw: [ClosedRange<Double>] = []
        try db.query("""
            SELECT utc,'m:'||issue,recovery,trip_id FROM monitoring_event
            UNION ALL
            SELECT d.utc,'d:'||h.status||':'||h.code,h.kind='not_reported',d.trip_id
            FROM dtc_history h JOIN diagnostic_receipt d ON d.id=h.scan
            ORDER BY 1,3
            """) { row in
            try Task.checkCancellation()
            guard let issue = DriveSQL.string(row, 1) else { return }
            let stamp = sqlite3_column_double(row, 0)
            if sqlite3_column_type(row, 3) == SQLITE_INTEGER { ids.insert(sqlite3_column_int64(row, 3)) }
            if sqlite3_column_int(row, 2) != 0 {
                raw.append((open.removeValue(forKey: issue) ?? stamp)...stamp)
            } else if open[issue] == nil {
                open[issue] = stamp
            }
        }
        raw += open.values.map { $0...Double.infinity }
        // Cover upgraded archives that lack a complete DTC event stream.
        var episodes: [String: Int] = [:]
        try db.query("""
            SELECT 'd:'||h.status||':'||h.code,COUNT(*) FROM dtc_history h
            JOIN diagnostic_receipt d ON d.id=h.scan
            WHERE h.kind IN ('first_seen','reappeared') GROUP BY h.status,h.code
            """) { row in
            if let key = DriveSQL.string(row, 0) { episodes[key] = Int(sqlite3_column_int64(row, 1)) }
        }
        try db.query("SELECT first_utc,absent_utc,appearances,'d:'||status||':'||code FROM dtc_finding") { row in
            guard let key = DriveSQL.string(row, 3) else { return }
            let start = sqlite3_column_double(row, 0)
            let end = DriveSQL.number(row, 1) ?? .infinity
            if (episodes[key] ?? 0) < sqlite3_column_int64(row, 2) || (end == .infinity && open[key] == nil) {
                raw.append(start...(end < start ? Double.infinity : end))
            }
        }
        for period in raw.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = periods.last, period.lowerBound <= last.upperBound {
                periods[periods.count - 1] = last.lowerBound...max(last.upperBound, period.upperBound)
            } else {
                periods.append(period)
            }
        }
    }

    func intersects(id: Int64, start: Double, end: Double) -> Bool {
        if ids.contains(id) { return true }
        var lo = 0
        var hi = periods.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if periods[mid].upperBound < start { lo = mid + 1 }
            else { hi = mid }
        }
        return lo < periods.count && periods[lo].lowerBound <= end
    }
}

private struct TripValues {
    var values: [Double] = []
    var first: Double?
    var last: Double?

    mutating func add(_ value: Double, at time: Double) {
        // Count a received PID at most once and keep long stops from
        // swamping shorter observations. Time is monotonic within each trip.
        if let last, time - last < 1 { return }
        if first == nil { first = time }
        values.append(value)
        last = time
    }

    func result(for metric: PassportMetric) -> Double? {
        if metric == .warmup { return values.first }
        guard let first, let last, last - first >= 20 else { return nil }
        if metric == .idleSpread {
            guard values.count >= 10 else { return nil }
            let sorted = values.sorted()
            let trim = values.count / 10
            return sorted[values.count - 1 - trim] - sorted[trim]
        }
        guard values.count >= (metric == .oxygen1 || metric == .oxygen2 ? 3 : 5) else { return nil }
        return MonitoringBaseline.median(values)
    }
}

private struct PassportTrip {
    struct Sample {
        let value: Double
        let tick: Double
        let frame: Int64
    }

    var buckets: [PassportKey: TripValues] = [:]
    var unsafe = false
    private var latest: [DriveSignal: Sample] = [:]
    private var frame: Int64?
    private var tick = 0.0
    private var utc = 0.0
    private var modeSince = 0.0
    private var idle: Bool?
    private var closedSince: Double?
    private var rate: Double?
    private var calibration: Double?
    private var warming = Warming()
    private var modelKnown = false
    private var warmed = false
    private var hadBreak = false

    static func collect(_ db: DriveSQL, id: Int64) throws -> Self {
        var trip = Self()
        // The existing unique index on (trip_id,elapsed) and reading PK provide
        // streaming order. Never materialize the full vehicle history or raw BLOBs.
        try db.query("""
            SELECT f.id,f.elapsed,f.utc,f.discontinuous,f.rpm,f.rate,f.calibration,
                   f.fuel_method=? AND f.fuel_valid_for>=0,
                   r.signal,r.offset,r.value,r.quality='received',r.bytes='0200',r.utc
            FROM frame f LEFT JOIN reading r ON r.frame_id=f.id
            WHERE f.trip_id=? ORDER BY f.elapsed
            """, [.text(FuelRate.method), .integer(id)]) { row in
            let frame = sqlite3_column_int64(row, 0)
            if trip.frame != frame {
                try Task.checkCancellation()
                if trip.frame != nil { trip.summarize() }
                let time = sqlite3_column_double(row, 1)
                let gap = trip.frame != nil && (time <= trip.tick || time - trip.tick > TripInterval.maximumGap)
                if gap || sqlite3_column_int(row, 3) != 0 || sqlite3_column_double(row, 4) <= 0 {
                    trip.reset()
                }
                trip.frame = frame
                trip.tick = time
                trip.utc = sqlite3_column_double(row, 2)
                trip.rate = DriveSQL.number(row, 5)
                trip.calibration = DriveSQL.number(row, 6)
                trip.modelKnown = sqlite3_column_int(row, 7) == 1
            }
            guard let number = UInt8(exactly: sqlite3_column_int64(row, 8)),
                  let signal = DriveSignal(rawValue: number) else { return }
            let offset = sqlite3_column_double(row, 9)
            let age = trip.utc - sqlite3_column_double(row, 13)
            guard sqlite3_column_int(row, 11) == 1, let value = DriveSQL.number(row, 10), value.isFinite,
                  offset <= 0, offset >= -signal.pollDeadline, abs(age + offset) < 2,
                  signal != .fuelStatus || (value == 2 && sqlite3_column_int(row, 12) == 1) else {
                trip.latest[signal] = nil
                if signal == .fuelStatus { trip.closedSince = nil }
                return
            }
            let received = trip.tick + offset
            if signal == .fuelStatus, trip.closedSince == nil
                || received - (trip.latest[signal]?.tick ?? -.infinity) > signal.pollDeadline {
                trip.closedSince = received
            }
            trip.latest[signal] = Sample(value: value, tick: received, frame: frame)
        }
        if trip.frame != nil { trip.summarize() }
        return trip
    }

    private mutating func reset() {
        latest.removeAll(keepingCapacity: true)
        closedSince = nil
        idle = nil
        warmed = false
        warming = Warming()
        hadBreak = true
    }

    private func fresh(_ signal: DriveSignal, current: Bool = false) -> Sample? {
        guard let sample = latest[signal], (!current || sample.frame == frame),
              sample.tick <= tick, tick - sample.tick <= signal.pollDeadline else { return nil }
        return sample
    }

    private mutating func summarize() {
        guard let coolant = fresh(.coolant, current: true)?.value, (-40...215).contains(coolant) else {
            reset()
            return
        }
        // No hot excursion can become part of the frozen reference, even if
        // live monitoring was disabled or the issue event couldn't be saved.
        if coolant >= Double(ThermalThresholds.standard.warning) { unsafe = true }
        guard let rpm = fresh(.rpm, current: true)?.value, (1...16_384).contains(rpm) else {
            reset()
            return
        }
        if coolant >= 75 { warmed = true }
        guard let speed = fresh(.speed)?.value, (0...255).contains(speed) else {
            idle = nil
            warming = Warming()
            return
        }
        let stopped = speed == 0
        let load = fresh(.load).flatMap { (0...100).contains($0.value) && tick - $0.tick <= 12 ? $0.value : nil }
        let pressure = fresh(.map).flatMap { (0...255).contains($0.value) && $0.value > 0 ? $0.value : nil }
        if !hadBreak, let value = warming.observe(tick, coolant: coolant, stopped: stopped, load: load) {
            buckets[value.key, default: .init()].add(value.minutes, at: tick)
        }
        guard warmed, coolant >= 65, stopped ? (500..<1200).contains(rpm) : speed >= 10 else {
            idle = nil
            return
        }
        if idle != stopped { idle = stopped; modeSince = tick }
        guard tick - modeSince >= 10 else { return }
        let rpmBand = Int(rpm) / 1000 * 1000
        let speedBand = speed < 50 ? "10–49" : (speed < 90 ? "50–89" : "90+")
        let mode = stopped ? "Холостой ход" : "\(speedBand) км/ч · \(rpmBand)–\(rpmBand + 999) об/мин"
        let temperature = coolant < 80 ? "ОЖ 65–79 °C" : "ОЖ от 80 °C"
        let measuredLoad = load.map { "нагрузка \(band($0, step: 25, upper: 100)) %" }
        let pressureBand = pressure.map { "впуск \(band($0, step: 20, upper: 255)) кПа" }
        guard let effort = measuredLoad ?? pressureBand else { return }
        let context = "\(effort) · \(temperature)"
        let mixtureStart = fresh(.fuelStatus) == nil ? nil : closedSince
        func accepted(_ signal: DriveSignal) -> Sample? {
            guard let sample = fresh(signal, current: true), sample.tick >= modeSince else { return nil }
            return sample
        }
        let measurements: [(DriveSignal, PassportMetric)] = [
            (.coolant, .coolant), (.map, .manifold), (.load, .load), (.intake, .intake),
            (.shortTrim, .shortTrim), (.longTrim, .longTrim), (.oxygen1, .oxygen1), (.oxygen2, .oxygen2),
            (.adapterVoltage, .adapterVoltage), (.ecuVoltage, .ecuVoltage)
        ]
        for (signal, metric) in measurements {
            guard let sample = accepted(signal) else { continue }
            let condition: String
            switch metric {
            case .coolant: condition = effort
            case .manifold:
                guard measuredLoad != nil, pressure != nil else { continue }
                condition = context
            case .load:
                guard let pressureBand, load != nil else { continue }
                condition = "\(pressureBand) · \(temperature)"
            case .shortTrim, .longTrim, .oxygen1, .oxygen2:
                guard let mixtureStart, sample.tick >= mixtureStart else { continue }
                condition = context
            default: condition = context
            }
            let key = PassportKey(metric: metric, mode: mode, referenceLoad: condition)
            buckets[key, default: .init()].add(sample.value, at: sample.tick)
        }
        if stopped {
            for metric in [PassportMetric.idleSpeed, .idleSpread] {
                let key = PassportKey(metric: metric, mode: mode, referenceLoad: context)
                buckets[key, default: .init()].add(rpm, at: tick)
            }
            if modelKnown, let rate, rate.isFinite, rate > 0, let calibration, calibration.isFinite, calibration > 0,
               let mixtureStart, fresh(.speed, current: true) != nil,
               [DriveSignal.rpm, .map, .intake, .commandedLambda].allSatisfy({ (fresh($0)?.tick ?? -.infinity) >= mixtureStart }),
               let lambda = fresh(.commandedLambda)?.value, (0.97...1.03).contains(lambda) {
                let key = PassportKey(metric: .idleFuel, mode: mode, referenceLoad: context, calibration: calibration)
                buckets[key, default: .init()].add(rate, at: tick)
            }
        }
    }

    private func band(_ value: Double, step: Int, upper: Int) -> String {
        let base = min(Int(value), upper - 1) / step * step
        let top = base + step < upper ? base + step - 1 : upper
        return "\(base)–\(top)"
    }

    private struct Warming {
        var previous: Double?
        var crossing: Double?
        var mode: Bool?
        var initialLoad: Int?
        var done = false

        mutating func observe(_ time: Double, coolant: Double, stopped: Bool, load: Double?)
            -> (key: PassportKey, minutes: Double)? {
            defer { previous = coolant }
            guard !done else { return nil }
            if crossing == nil, let previous, previous < 40, coolant >= 40, coolant < 70, let load {
                crossing = time
                mode = stopped
                initialLoad = Int(load / 25)
            }
            guard let crossing else { return nil }
            guard mode == stopped, let load, Int(load / 25) == initialLoad, coolant >= 40 else {
                done = true
                return nil
            }
            guard coolant >= 70 else { return nil }
            done = true
            guard time - crossing >= 30 else { return nil }
            let lower = min(3, Int(load / 25)) * 25
            let key = PassportKey(metric: .warmup, mode: stopped ? "На месте" : "В движении",
                                  referenceLoad: "нагрузка \(lower)–\(lower == 75 ? 100 : lower + 24) %")
            return (key, (time - crossing) / 60)
        }
    }
}
