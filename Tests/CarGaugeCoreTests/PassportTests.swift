import Foundation
import Testing
@testable import CarGaugeCore

private let referenceTime = Date(timeIntervalSince1970: 1_798_000_000)

private func scratchURL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("Passport-\(UUID()).sqlite")
}

private func removeScratch(_ url: URL) {
    for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
}

private func samples(_ values: [Double], exclude: Set<Int> = []) -> [PassportSample] {
    values.enumerated().map { index, value in
        .init(id: Int64(index), date: referenceTime + Double(index - values.count + 1) * 86_400,
              value: value, count: 15, excluded: exclude.contains(index))
    }
}

private let mapKey = PassportKey(metric: .manifold, mode: "idle", referenceLoad: "low")

@Test func passportHistoryHasFrozenReferencesAndRequiresPersistenceAndRecovery() {
    let baseline = [Double](repeating: 31, count: 5)
    let outliers = [Double](repeating: 44, count: 100)
    let values = baseline + [39, 39, 32] + outliers + [31, 31]
    let series = PassportSeries.analyze(samples(values), key: mapKey, now: referenceTime)
    #expect(series.center == 31)
    #expect(series.upper == 36)
    #expect(series.lower == 26)
    #expect(series.points[5].state == .watch)
    #expect(series.points[6].state == .watch)
    #expect(series.points[7].state == .reference)
    #expect(series.points[10].state == .deviation)
    #expect(series.points.suffix(3).map(\.state) == [.deviation, .deviation, .recovered])
    #expect(series.trends.map(\.id) == [7, 30, 90])
    #expect(series.trends.map(\.count) == [7, 30, 90])
    #expect(series.trends.first?.current == 44)
    #expect(series.trends.first?.previous == 44)
}

@Test func passportRejectsContaminatedPeriodsAmbiguousHistoryAndSingleExcursions() {
    let values = [32.0, 33, 80, 31, 30, 32, 33, 50, 50, 50, 31, 31, 31]
    let dirty = PassportSeries.analyze(samples(values, exclude: [2, 8, 11]), key: mapKey, now: referenceTime)
    #expect(dirty.points[4].state == .learning)
    #expect(dirty.center == 32)
    #expect(!dirty.points.contains { $0.state == .deviation })
    #expect(dirty.trends[0].count == 5)
    let interrupted = PassportSeries.analyze(samples(values, exclude: [2, 11]), key: mapKey, now: referenceTime)
    #expect(interrupted.state == .deviation)
    #expect(interrupted.points[11].excluded)
    let broad = PassportSeries.analyze(samples([1, 25, 50, 75, 100]), key: mapKey, now: referenceTime)
    #expect(broad.center == nil)
    #expect(broad.state == .learning)
}

@Test func passportGradualShiftAndDescriptiveFuelCannotCreateAnAlert() {
    let values = samples([31, 31, 31, 31, 31, 31, 33, 34, 35, 37])
    let series = PassportSeries.analyze(values, key: mapKey, now: referenceTime)
    #expect(series.state == .deviation)
    #expect(series.explanation.contains("Постепенный"))
    for metric in [PassportMetric.idleFuel, .oxygen1, .oxygen2, .warmup, .intake] {
        let key = PassportKey(metric: metric, mode: "idle", referenceLoad: "low")
        let observation = PassportSeries.analyze(values, key: key, now: referenceTime)
        #expect(observation.observationOnly && observation.state == .watch)
        #expect(!observation.points.contains { $0.state == .deviation })
    }
}

#if DEBUG
@Test func passportReadsRecordedTripsAfterRestartAndCorrelatesTheSameOperatingConditions() async throws {
    let url = scratchURL()
    defer { removeScratch(url) }
    try await TelemetryArchive(url: url).seedInsightsFixture(now: referenceTime)
    let reader = try DriveSQL(url: url)
    try reader.execute("PRAGMA query_only=ON")
    let cache = PassportCache()
    let report = try reader.transaction(readOnly: true) { try PassportReport.read(reader, now: referenceTime, cache: cache) }
    #expect(cache.statistics.hits == 0)
    #expect(cache.statistics.trips == 21)
    #expect(report.tripCount == 21)
    #expect(report.excludedTrips == 0)
    #expect(report.series.first?.state == .deviation)
    let deviations = report.series.filter { $0.state == .deviation }
    #expect(Set(deviations.map(\.metric)) == [.longTrim, .manifold])
    for item in deviations {
        #expect(item.points.count == 21)
        #expect(item.points.last?.id == 21)
        #expect(item.related.count == 1)
        #expect(item.trends[0].current != nil && item.trends[0].previous != nil)
    }
    #expect(report.series.contains { $0.metric == .idleFuel })
    #expect(!report.series.contains { $0.metric == .warmup })
    #expect(report.series.contains { $0.metric == .manifold && $0.state == .reference && $0.context.contains("км/ч") })
    let writer = try DriveSQL(url: url)
    try writer.execute("""
        INSERT INTO monitoring_event VALUES('event','issue','critical',1,\(referenceTime.timeIntervalSince1970 - 129),21,0,x'');
        INSERT INTO dtc_finding VALUES('stored','P0115',\(referenceTime.timeIntervalSince1970 - 86400 - 129),1,NULL,1,20,'can');
        """)
    let blocked = try PassportReport.read(reader, now: referenceTime, cache: cache)
    #expect(cache.statistics.hits == 21)
    #expect(blocked.activeCodes == ["P0115"])
    #expect(blocked.excludedTrips == 2)
    #expect(blocked.series.first?.state != .deviation)
    // External in-place modification of immutable frames requires an explicit cache reset.
    cache.removeAll()
    try writer.execute("UPDATE reading SET quality='noData' WHERE signal=3")
    let muted = try PassportReport.read(reader, now: referenceTime, cache: cache)
    #expect(cache.statistics.hits == 21)
    #expect(!muted.series.contains { $0.metric == .longTrim || $0.metric == .idleFuel })
    #expect(muted.series.contains { $0.metric == .manifold })
}

@Test func passportCacheIsBoundedAndIsolatedFromOtherArchives() async throws {
    let a = scratchURL()
    let b = scratchURL()
    defer { removeScratch(a); removeScratch(b) }
    try await TelemetryArchive(url: a).seedInsightsFixture(now: referenceTime)
    try await TelemetryArchive(url: b).seedInsightsFixture(now: referenceTime)
    let first = try DriveSQL(url: a)
    let second = try DriveSQL(url: b)
    try second.execute("UPDATE reading SET value=25 WHERE signal=11")
    let cache = PassportCache(maximumTrips: 3, maximumPoints: 48)
    let original = try PassportReport.read(first, now: referenceTime, cache: cache)
    #expect(cache.statistics.trips <= 3 && cache.statistics.points <= 48 && cache.statistics.hits == 0)
    let cached = try PassportReport.read(first, now: referenceTime, cache: cache)
    #expect(cached.series.count == original.series.count)
    let hits = cache.statistics.hits
    #expect(hits > 0)
    let other = try PassportReport.read(second, now: referenceTime, cache: cache)
    #expect(cache.statistics.hits == hits)
    #expect(other.series.filter { $0.metric == .manifold }.allSatisfy { $0.center == 25 })
    #expect(original.series.contains { $0.metric == .manifold && $0.state == .deviation })
}

#endif

@Test func passportDoesNotBridgeWarmupGapsOrLearnFromMissingRpm() async throws {
    let url = scratchURL()
    defer { removeScratch(url) }
    let archive = TelemetryArchive(url: url)
    for trip in 1...4 {
        let start = referenceTime - Double(5 - trip) * 86_400
        let owner = UUID()
        for index in 0...45 {
            let time = Double(index * 2)
            let stamp = start + time
            let temperature = trip == 2 ? 52.0 + Double(index) : min(86, 38 + Double(index) * 1.5)
            let speed = trip == 3 && index == 12 ? 11.0 : 0.0
            let rpm: Double? = trip == 4 && index == 12 ? nil : 820
            var inputs: [(DriveSignal, Double)] = [(.coolant, temperature), (.speed, speed), (.load, 14), (.map, 38)]
            if let rpm { inputs.append((.rpm, rpm)) }
            let batch = inputs.map { signal, value in
                DriveReading(signal: signal, value: value, bytes: [], timestamp: stamp, monotonic: time)
            }
            _ = try await archive.record(owner: owner, frame: TripFrame(timestamp: stamp, monotonic: time, readings: batch,
                                                                        rpm: rpm, speed: speed, fuel: nil))
        }
        try await archive.end(owner: owner, reason: "engine_stopped")
    }
    let reader = try DriveSQL(url: url)
    let report = try PassportReport.read(reader, now: referenceTime)
    let warmup = try #require(report.series.first { $0.metric == .warmup })
    #expect(warmup.points.map(\.id) == [1])
    #expect(warmup.points.first?.value == 40.0 / 60)
    #expect(warmup.observationOnly)
    try reader.execute("UPDATE reading SET offset=-10,utc=utc-10 WHERE signal=12")
    let stale = try PassportReport.read(reader, now: referenceTime)
    #expect(stale.series.isEmpty)
    #expect(stale.excludedTrips == 4)
}

@Test func passportSeedOutlierIsObservedAndCanStartAPersistentShift() {
    let coolant = PassportKey(metric: .coolant, mode: "idle", referenceLoad: "low")
    for outlier in [100.0, 80.0] {
        let baseline = [90.0, 90, 90, 90, outlier]
        let summary = PassportSeries.analyze(samples(baseline), key: coolant, now: referenceTime)
        #expect(summary.lower == 86 && summary.upper == 94)
        #expect(summary.state == .watch && summary.points.last?.state == .watch)
        let persistent = PassportSeries.analyze(samples(baseline + [outlier, outlier]), key: coolant, now: referenceTime)
        #expect(persistent.points.suffix(3).map(\.state) == [.watch, .watch, .deviation])
        let recovered = PassportSeries.analyze(samples(baseline + [90]), key: coolant, now: referenceTime)
        #expect(recovered.state == .reference)
    }
}

@Test func passportLabelsAreDistinctAcrossFuelCalibrations() throws {
    let points = samples([1, 1, 1, 1, 1])
    var values: [PassportKey: [PassportSample]] = [:]
    for factor in [1.0, 1.01542, 1.01543] {
        let key = PassportKey(metric: .idleFuel, mode: "Холостой ход", referenceLoad: "до 25 %", calibration: factor)
        values[key] = points
    }
    let series = try PassportSeries.ordered(values, now: referenceTime)
    #expect(Set(series.map(\.context)).count == 3)
    #expect(series.allSatisfy { $0.context.contains("калибровка") })
}

@Test func passportRejectsAnOverheatEvenIfRPMIsLostOrZero() async throws {
    let url = scratchURL()
    defer { removeScratch(url) }
    let archive = TelemetryArchive(url: url)
    for trip in 1...3 {
        let start = referenceTime - Double(trip) * 86_400
        let owner = UUID()
        for index in 0...25 {
            let time = Double(index * 2)
            let stamp = start + time
            let last = index == 25
            let rpm: Double? = last ? (trip == 1 ? 0 : nil) : 850
            var inputs: [(DriveSignal, Double)] = [(.coolant, last ? 105 : 88), (.speed, 0), (.load, 14), (.map, 38)]
            if let rpm { inputs.append((.rpm, rpm)) }
            let batch = inputs.map { signal, value in
                let stale = trip == 3 && last && signal == .coolant ? 10.0 : 0
                return DriveReading(signal: signal, value: value, bytes: [], timestamp: stamp - stale, monotonic: time - stale)
            }
            _ = try await archive.record(owner: owner, frame: TripFrame(timestamp: stamp, monotonic: time, readings: batch,
                                                                        rpm: rpm, speed: 0, fuel: nil))
        }
        try await archive.end(owner: owner, reason: "engine_stopped")
    }
    let reader = try DriveSQL(url: url)
    let report = try PassportReport.read(reader, now: referenceTime)
    #expect(report.excludedTrips == 2)
    let series = try #require(report.series.first { $0.metric == .coolant })
    #expect(Set(series.points.filter(\.excluded).map(\.id)) == Set<Int64>([1, 2]))
}

@Test func passportDoesNotCorrelateCommonReturnsOrHistoricExcursions() throws {
    let second = PassportKey(metric: .longTrim, mode: "idle", referenceLoad: "low")
    let a = samples([31,31,31,31,31,48,48,48,31,48,31])
    let b = a.enumerated().map { index, sample in
        PassportSample(id: [8,10].contains(index) ? sample.id : sample.id+100,
                       date: sample.date, value: sample.value, count: sample.count, excluded: false)
    }
    let different = try PassportSeries.ordered([mapKey:a,second:b],now:referenceTime)
    #expect(different.allSatisfy { $0.state == .deviation })
    #expect(different.allSatisfy { $0.related.isEmpty })
    let stale = try PassportSeries.ordered([mapKey:a,second:a],now:referenceTime+31*86400)
    #expect(stale.allSatisfy { $0.state != .deviation && $0.related.isEmpty })
    #expect(stale.allSatisfy { $0.points.last?.state == .deviation })
    let otherMode = PassportKey(metric:.longTrim,mode:"driving",referenceLoad:"low")
    let differentMode = try PassportSeries.ordered([mapKey:a,otherMode:a],now:referenceTime)
    #expect(differentMode.allSatisfy { $0.related.isEmpty })
}

@Test func passportRequiresContiguousLearningAcrossLongAbsence() {
    var values = samples([31,31,31,31,31,31])
    let last = values.removeLast()
    values[4] = PassportSample(id:4,date:referenceTime + 17*86400,value:31,count:10,excluded:true)
    values.append(PassportSample(id:5,date:referenceTime + 35*86400,value:last.value,count:10,excluded:false))
    let result = PassportSeries.analyze(values,key:mapKey,now:referenceTime+35*86400)
    #expect(result.center == nil)
    #expect(result.state == .learning)
}

#if DEBUG
@Test func passportMissingReappearanceJournalCannotCertifyTraining() async throws {
    let url = scratchURL()
    defer { removeScratch(url) }
    let archive = TelemetryArchive(url:url)
    try await archive.seedInsightsFixture(now:referenceTime)
    _ = try await archive.passportReport(now:referenceTime)
    let writer = try DriveSQL(url:url)
    try writer.execute("""
        INSERT INTO dtc_finding VALUES('stored','P0115',\(referenceTime.timeIntervalSince1970 - 86400 - 129),
                                      \(referenceTime.timeIntervalSince1970 - 15),NULL,2,21,'can');
        """)
    let result = try await archive.passportReport(now:referenceTime)
    #expect(result.excludedTrips == 2)
    #expect(!result.series.contains { $0.state == .deviation })
}
#endif

@Test func passportLongPauseDoesNotResolveOrReannounceAnOldDeviation() {
    var values = samples([31,31,31,31,31,50,50,50])
    let now = referenceTime + 50*86400
    let stale = PassportSeries.analyze(values,key:mapKey,now:now)
    #expect(stale.state == .inactive)
    #expect(stale.center == 31)
    #expect(stale.trends[0].current == nil && stale.trends[1].current == nil)
    #expect(stale.trends[2].current != nil)
    values.append(.init(id:8,date:now,value:31,count:10,excluded:false))
    #expect(PassportSeries.analyze(values,key:mapKey,now:now).state == .inactive)
    values.append(.init(id:9,date:now+86400,value:32,count:10,excluded:false))
    #expect(PassportSeries.analyze(values,key:mapKey,now:now+86400).state == .recovered)
}

#if DEBUG
@Test func passportUsesIndependentDTCIntervalsWhenHistoryComplete() async throws {
    let url = scratchURL()
    defer { removeScratch(url) }
    let archive = TelemetryArchive(url:url)
    try await archive.seedInsightsFixture(now:referenceTime)
    let writer = try DriveSQL(url:url)
    let base = referenceTime.timeIntervalSince1970 - 20*86400
    for (index, kind) in [(0,"first_seen"),(2,"not_reported"),(19,"reappeared")] {
        try writer.execute("""
            INSERT INTO diagnostic_receipt VALUES('scan\(index)',\(base + Double(index*86400) - 60),NULL,x'');
            INSERT INTO dtc_history VALUES('scan\(index)','stored','P0115','\(kind)');
            """)
    }
    try writer.execute("""
        INSERT INTO dtc_finding VALUES('stored','P0115',\(base-60),\(base+19*86400-60),NULL,2,20,'can');
        """)
    let result = try await archive.passportReport(now:referenceTime)
    #expect(result.excludedTrips == 5)
    let manifold = try #require(result.series.first { $0.metric == .manifold })
    #expect(manifold.points.filter(\.excluded).map(\.id) == [1,2,3,20,21])
}
#endif

@Test func passportDoesNotCorrelateUnconfirmedReversal() throws {
    let second = PassportKey(metric: .longTrim, mode: "idle", referenceLoad: "low")
    let values: [Double] = [31,31,31,31,31,48,48,48,20,20]
    let pending = samples(values)
    let before = try PassportSeries.ordered([mapKey:pending, second:pending], now:referenceTime)
    #expect(before.allSatisfy { $0.state == .deviation && !$0.explanation.contains("выше") })
    #expect(before.allSatisfy { $0.related.isEmpty })
    let confirmed = samples(values + [20])
    let after = try PassportSeries.ordered([mapKey:confirmed, second:confirmed], now:referenceTime)
    #expect(after.allSatisfy { $0.state == .deviation && $0.explanation.contains("ниже") && !$0.related.isEmpty })
}
