import Foundation
import Testing
@testable import CarGaugeCore

private let iso: Calendar = {
    var calendar = Calendar(identifier: .iso8601)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar
}()

private let midnight = iso.date(from: DateComponents(year: 2026, month: 12, day: 23))!

private extension TelemetryArchive {
    // The feature extends an already opened v2 database without a data rewrite.
    func migratePriceTable() throws { try database().execute(OperatingReport.schema) }
}

private struct OperatingFixture {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let dbURL: URL
    let archive: TelemetryArchive

    init() async throws {
        dbURL = dir.appendingPathComponent("trips.sqlite")
        archive = TelemetryArchive(url: dbURL)
        try await archive.migratePriceTable()
    }

    func report(_ period: OperatingPeriod = .all, now: Date = midnight + 3600) throws -> OperatingReport {
        let db = try DriveSQL(url: dbURL)
        try db.execute("PRAGMA query_only=ON")
        return try db.transaction(readOnly: true) {
            try OperatingReport.read(db, period: period, now: now, calendar: iso)
        }
    }

    func clean() { try? FileManager.default.removeItem(at: dir) }

    @discardableResult
    func record(_ frames: [TripFrame]) async throws -> Int64 {
        let owner = UUID()
        var id: Int64?
        for frame in frames { id = try await archive.record(owner: owner, frame: frame) }
        try await archive.end(owner: owner, reason: "finished")
        return try #require(id)
    }
}

private func sample(_ offset: Double, speed: Double? = 0, rate: Double? = 3.6,
                    rpm: Double? = 810, late: Double? = nil, clock: Double = 0,
                    calibration: Double = 1, validity: Double = 6) -> TripFrame {
    let tick = 100_000 + offset
    return TripFrame(timestamp: midnight + offset + clock, monotonic: tick, readings: [],
                     rpm: rpm, speed: speed, fuel: rate.map {
        FuelRate(litresPerHour: $0, baseLitresPerHour: $0 / calibration, calibration: calibration,
                 validUntil: tick + validity)
    }, estimatedEngineStart: late.map { midnight - $0 })
}

private func near(_ a: Double?, _ b: Double) -> Bool { a.map { abs($0 - b) < 1e-8 } ?? false }

@Test func operatingCrossingMidnightAndTariffSplitsOneRecordedTrapezoid() async throws {
    let fixtures = try await OperatingFixture()
    defer { fixtures.clean() }
    let id = try await fixtures.record([sample(-2, speed: 18), sample(2, speed: 54, rate: 10.8)])
    try await fixtures.archive.setOperatingPrice(rubles: 50, effective: midnight - 10)
    try await fixtures.archive.setOperatingPrice(rubles: 60, effective: midnight)
    let report = try fixtures.report()
    #expect(report.current.trips == 1)
    #expect(near(report.current.meanSpeed, 36))
    #expect(report.current.peakSpeed == 54)
    #expect(report.current.movingSeconds == 4)
    #expect(report.current.fuelCoverage == 1)
    #expect(near(report.current.distanceKm, 0.04))
    #expect(near(report.current.litres, 0.008))
    #expect(near(report.current.tripCost, 0.45))
    #expect(near(report.current.averageLitresPer100km, 20))
    #expect(near(report.current.costPerKm, 11.25))
    #expect(near(report.series.first?.totals.tripCost, 0.15))
    #expect(near(report.series.last?.totals.tripCost, 0.30))
    let previousDay = try fixtures.report(.custom(midnight - 500, midnight - 1)).current
    let today = try fixtures.report(.today).current
    #expect(near(previousDay.distanceKm, 0.015))
    #expect(near(today.distanceKm, 0.025))
    #expect(near(today.tripCost, 0.30))
    let detail = try OperatingReport.trip(DriveSQL(url: fixtures.dbURL), id: id)
    #expect(near(detail.tripCost, 0.45))
}

@Test func operatingOneSecondInTwentyDoesNotInventAutoStartFuelOrCoverage() async throws {
    let fixtures = try await OperatingFixture()
    defer { fixtures.clean() }
    try await fixtures.record([sample(0, late: 880), sample(1, late: 880), sample(20, late: 880)])
    try await fixtures.archive.setOperatingPrice(rubles: 67.15, effective: midnight)
    let totals = try fixtures.report().current
    #expect(totals.lateStarts == 1)
    #expect(totals.elapsedSeconds == 20 && totals.observedEngineSeconds == 1)
    #expect(totals.gaps == 1)
    #expect(near(totals.fuelCoverage, 0.05))
    #expect(totals.idleSeconds == 1 && totals.idleFuelSeconds == 1)
    #expect(near(totals.idleCost, 0.06715))
    #expect(near(totals.idleLitres, 0.001))
    #expect(totals.idleFraction == 1 && totals.meanSpeed == 0)
    #expect(totals.costPerKm == nil && totals.averageLitresPer100km == nil)
    #expect(totals.refuelCost == nil)
}

@Test func operatingNoSpeedNoRateExpiryCalibrationAndZeroRPMStaySeparate() async throws {
    let fixtures = try await OperatingFixture()
    defer { fixtures.clean() }
    try await fixtures.record([sample(1, speed: nil), sample(2, speed: nil), sample(3, speed: 10, rate: nil),
                               sample(4, speed: 30, validity: 0.25), sample(5, speed: 40),
                               sample(6, speed: 0, calibration: 2), sample(7, rpm: 0), sample(8, rpm: 0)])
    let totals = try fixtures.report(.today).current
    #expect(totals.elapsedSeconds == 7 && totals.observedEngineSeconds == 5)
    #expect(totals.movingSeconds == 2 && totals.transitionSeconds == 1 && totals.idleSeconds == 0)
    #expect(totals.distanceSeconds == 3 && totals.fuelSeconds == 1 && totals.pairedSeconds == 0)
    #expect(totals.averageLitresPer100km == nil && totals.tripCost == nil)
    #expect(totals.idleLitres == nil && totals.idleCost == nil && totals.pricedSeconds == 0)
    #expect(near(totals.litres, 0.001))
    #expect(near(totals.meanSpeed, 25))
}

@Test func operatingExplicitPriceTimelineDoesNotProjectBackAndEditsArePersistent() async throws {
    let fixtures = try await OperatingFixture()
    defer { fixtures.clean() }
    let archive = fixtures.archive
    try await fixtures.record([sample(1, speed: 36), sample(5, speed: 36)])
    let date = midnight + 3
    try await archive.setOperatingPrice(rubles: 57.51, effective: date)
    let reopened = TelemetryArchive(url: fixtures.dbURL)
    try await reopened.migratePriceTable()
    let record = try fixtures.report()
    let price = try #require(record.prices.first)
    #expect(record.current.pricedSeconds == 2 && record.current.fuelSeconds == 4)
    #expect(near(record.current.tripCost, 0.11502))
    #expect(near(record.current.costPerKm, 5.751))
    try await reopened.setOperatingPrice(rubles: 78, effective: date, replacing: price.id)
    #expect(try near(fixtures.report().current.tripCost, 0.156))
    await #expect(throws: OperatingError.priceConflict) {
        try await archive.setOperatingPrice(rubles: 55, effective: date)
    }
    for value in [Double.nan, 0, -3, 10.001] {
        await #expect(throws: OperatingError.price) {
            try await reopened.setOperatingPrice(rubles: value, effective: date)
        }
    }
    try await reopened.removeOperatingPrice(id: price.id)
    #expect(try fixtures.report().current.tripCost == nil)
    #expect(try fixtures.report().current.litres == 0.004)
}

@Test func operatingReceiptsAreSeparateFromModelAndMissingDatesAreUnassigned() async throws {
    let fixtures = try await OperatingFixture()
    defer { fixtures.clean() }
    let archive = fixtures.archive
    for (date, minor) in [(Optional(midnight), Int64?(212_050)), (midnight + 300, nil),
                          (midnight - 20_000, 134_789), (nil, 45_600)] {
        let fill = MaintenanceFill(date: .init(date), odometer: .init(), litres: 25,
                                   totalMinor: minor, fullTank: false)
        _ = try await archive.applyMaintenance(.saveFill(fill))
    }
    let day = try fixtures.report(.today)
    #expect(day.current.trips == 0 && day.current.refuels == 2)
    #expect(day.current.unknownRefuelCosts == 1 && day.unassignedFills == 1)
    #expect(near(day.current.refuelCost, 2120.5))
    #expect(day.current.purchasedLitres == 50)
    #expect(day.current.tripCost == nil && day.current.litres == nil)
    #expect(day.previous?.refuelCost == nil)
    let all = try fixtures.report()
    #expect(all.previous == nil && all.current.refuels == 4)
    #expect(near(all.current.refuelCost, 3924.39))
    #expect(all.series.map(\.totals.refuels).reduce(0,+) == 3)
}

@Test func operatingUnreliableClockDoesNotShiftDayOrCost() async throws {
    let fixtures = try await OperatingFixture()
    defer { fixtures.clean() }
    try await fixtures.record([sample(2), sample(3, clock: -3600)])
    let result = try fixtures.report(.today).current
    #expect(result.clockChanges == 1 && result.trips == 0 && result.litres == nil)
}

@Test func operatingWindowsRespectLeapYearsAndCalendarTime() throws {
    let now = iso.date(from: DateComponents(year: 2024, month: 3, day: 31, hour: 12))!
    let (month, previous) = try OperatingPeriod.month.windows(now: now, calendar: iso, earliest: nil)
    #expect(month?.duration == 30.5 * 86_400)
    #expect(previous?.duration == 29.0 * 86_400)
    let (week, priorWeek) = try OperatingPeriod.week.windows(now: now, calendar: iso, earliest: nil)
    #expect(week?.duration == 6.5 * 86_400 && priorWeek?.duration == week?.duration)
    let (year, _) = try OperatingPeriod.year.windows(now: now, calendar: iso, earliest: nil)
    #expect(year?.duration == 90.5 * 86_400)
    #expect(throws: OperatingError.period) {
        try OperatingPeriod.custom(midnight, now).windows(now: midnight, calendar: iso, earliest: nil)
    }
}

@Test func operatingContinuousUnknownRPMAndMultiplePriceChangesDoNotCreateFakeRecords() async throws {
    let fixtures = try await OperatingFixture()
    defer { fixtures.clean() }
    let archive = fixtures.archive
    try await archive.setOperatingPrice(rubles: 40, effective: midnight + 1.5)
    try await archive.setOperatingPrice(rubles: 60, effective: midnight + 2.5)
    try await archive.setOperatingPrice(rubles: 70, effective: midnight + 4)
    try await fixtures.record([sample(0), sample(3), sample(4, rpm: nil),
                               sample(5, rpm: nil), sample(6), sample(7)])
    let totals = try fixtures.report().current
    #expect(totals.gaps == 1 && totals.trips == 1)
    #expect(totals.observedEngineSeconds == 4 && totals.pricedSeconds == 2.5)
    #expect(near(totals.idleCost, 0.14))
    #expect(totals.pricedIdleSeconds == totals.pricedSeconds)
    #expect(totals.pricedPairedSeconds == totals.pricedSeconds)
    #expect(totals.costPerKm == nil)
}
