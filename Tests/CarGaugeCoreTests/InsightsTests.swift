import Foundation
import Testing
@testable import CarGaugeCore

@Test func missingTenPercentCannotIncreaseCalibration() async throws {
    let owner = UUID()
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(owner.uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let archive = TelemetryArchive(url: dir.appendingPathComponent("car.sqlite"))
    let start = Date(timeIntervalSince1970: 100_000)
    _ = try await archive.startCalibration(odometer: 1000, at: start - 1)
    for i in 0...12 {
        let rate = i < 10 ? FuelRate(litresPerHour: 3.6, baseLitresPerHour: 3.6, calibration: 1) : nil
        _ = try await archive.record(owner: owner, frame: TripFrame(timestamp: start + Double(i),
            monotonic: Double(i), readings: [], rpm: i > 10 ? 0 : 1500, speed: 36,
            fuel: rate, estimatedEngineStart: start))
    }
    let trip = try #require(try await archive.recentTrips().first)
    #expect(trip.fuelSeconds == 9 && trip.observedEngineSeconds == 10)
    await #expect(throws: FuelCalibrationError.coverage) {
        try await archive.finishCalibration(odometer: 1000.09, litres: 0.010, at: start + 13, attestsCoverage: true)
    }
    #expect(try await archive.calibration().factor == 1)
}

@Test func modeBoundaryPersistsAndDeclaredLambdaIsRequired() {
    var gate = FuelObservationGate()
    var samples = [DriveSignal: DriveReading]()
    func set(_ key: DriveSignal, _ t: Double, _ value: Double, _ bytes: [UInt8] = []) {
        samples[key] = DriveReading(signal: key, value: value, bytes: bytes, timestamp: Date(timeIntervalSince1970: t), monotonic: t)
    }
    func rate(_ t: Double) -> FuelRate? {
        gate.update(samples, now: t, profile: true, lambdaRequired: true, calibration: 1)
    }
    set(.fuelStatus, 0, 2, [2,0])
    set(.rpm, 0, 900)
    set(.map, 0, 32)
    set(.intake, 0, 21)
    #expect(rate(0) == nil)
    set(.commandedLambda, 0, 1)
    #expect(rate(0) != nil)
    set(.fuelStatus, 1, 4, [4,0])
    #expect(rate(1) == nil)
    set(.fuelStatus, 1.5, 2, [2,0])
    #expect(rate(1.5) == nil)
    set(.rpm, 2, 900)
    set(.fuelStatus, 2, 2, [2,0])
    #expect(rate(2) == nil)
    set(.map, 2, 32)
    set(.intake, 2, 21)
    #expect(rate(2) == nil)
    set(.commandedLambda, 2, 1)
    #expect(rate(2) != nil)
    for t in [6.0, 10, 13] {
        set(.fuelStatus, t, 2, [2,0])
        set(.rpm, t, 900)
        set(.map, t, 32)
        #expect(rate(t) != nil)
    }
    #expect(rate(13)?.validUntil == 14)
    #expect(rate(14.1) == nil)
}

@Test func modeMustBeReestablishedBeforeReusingInputs() {
    var gate = FuelObservationGate()
    var samples = [DriveSignal: DriveReading]()
    func refresh(_ t: Double, status: Bool) {
        for (signal, value) in [(DriveSignal.fuelStatus, 2.0), (.rpm, 850), (.map, 32), (.intake, 21), (.commandedLambda, 1)] {
            if status != (signal == .fuelStatus) { continue }
            samples[signal] = DriveReading(signal: signal, value: value, bytes: status ? [2,0] : [],
                                            timestamp: Date(timeIntervalSince1970: t), monotonic: t)
        }
    }
    func rate(_ t: Double) -> FuelRate? {
        gate.update(samples, now: t, profile: true, lambdaRequired: true, calibration: 1)
    }
    refresh(0, status: true)
    refresh(0, status: false)
    #expect(rate(0) != nil)
    samples[.fuelStatus] = nil
    #expect(rate(1) == nil)
    refresh(1.5, status: false)
    refresh(2, status: true)
    #expect(rate(2) == nil)
    refresh(2.1, status: false)
    #expect(rate(2.1) != nil)
    gate.engineBoundary(at: 2.2)
    #expect(rate(2.3) == nil)
    refresh(2.4, status: false)
    #expect(rate(2.4) == nil)
    refresh(2.5, status: true)
    #expect(rate(2.5) != nil)
}

#if DEBUG
@Test func insightsSnapshotSurvivesUpgradeAndConcurrentPriceEdit() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("car.sqlite")
    let now = Date(timeIntervalSince1970: 1_798_000_000)
    do {
        let archive = TelemetryArchive(url: file)
        try await archive.seedInsightsFixture(now: now)
        _ = try await archive.applyMaintenance(.saveFill(MaintenanceFill(date: .init(now - 150),
             odometer: .init(), litres: 20, unitPriceMinor: 6240, totalMinor: 124800,
             fuel: "АИ-95", fullTank: true)))
        try DriveSQL(url: file).run("DROP TABLE operating_price", [])
    }
    let archive = TelemetryArchive(url: file)
    #expect(try await archive.operatingPrices().isEmpty)
    let clock = ContinuousClock()
    let start = clock.now
    async let initial = archive.passportReport(now: now)
    try await archive.setOperatingPrice(rubles: 62.4, effective: now - 60 * 86400)
    let stats = try await archive.operatingReport(period: .all, now: now)
    let first = try await initial
    let warm = clock.now
    let second = try await archive.passportReport(now: now)
    print("21 trips, both reports and price write", start.duration(to: warm), "cached passport", warm.duration(to: clock.now))
    #expect(stats.current.trips == 21)
    #expect(stats.current.refuelCost == 1248)
    #expect((stats.current.tripCost ?? 0) > 0)
    #expect(first.series.filter { $0.state == .deviation }.count >= 2)
    #expect(first.series.map(\.id) == second.series.map(\.id))
    try DriveSQL(url: file).execute("UPDATE trip SET finish = 'link_lost' WHERE id IN (19,20)")
    let separate = try await archive.passportReport(now: now)
    #expect(separate.series.contains { $0.state == .deviation })
    try DriveSQL(url: file).execute("UPDATE trip SET engine_start_utc=(SELECT started_utc-100 FROM trip WHERE id=19) WHERE id IN (20,21)")
    let interrupted = try await archive.passportReport(now: now)
    #expect(!interrupted.series.contains { $0.state == .deviation })
    #expect(interrupted.excludedTrips >= 2)
    let reopened = TelemetryArchive(url: file)
    #expect(try await reopened.operatingPrices().first?.rubles == 62.4)
    #expect(try await reopened.recentTrips().count == 21)
}
#endif
