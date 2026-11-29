@testable import CarGaugeCore
import Foundation
import Testing

private func measured(_ signal: DriveSignal, _ value: Double, _ time: Double, bytes: [UInt8] = []) -> DriveReading {
    .init(signal: signal, value: value, bytes: bytes, timestamp: Date(timeIntervalSince1970: time), monotonic: time)
}

private func frame(_ time: Double, _ utc: Double? = nil, rate: FuelRate? = nil, speed: Double? = 36) -> TripFrame {
    .init(timestamp: Date(timeIntervalSince1970: utc ?? time), monotonic: time, readings: [], rpm: 850, speed: speed, fuel: rate)
}

private func density(_ rate: Double, sample: Double, expiry: Double, calibration: Double = 1) -> FuelRate {
    .init(litresPerHour: rate * calibration, baseLitresPerHour: rate, calibration: calibration, validUntil: expiry,
          provenance: .init(method: .speedDensity, version: SpeedDensity.modelVersion,
                            sampledAt: sample, useOfCommandedLambda: true))
}

@Test func partialFuelUsesOnlyTheWindowSupportedByEarlyAndLateSamples() throws {
    let early = frame(10, rate: density(3.6, sample: 9.5, expiry: 11), speed: 36)
    let late = frame(13, rate: density(7.2, sample: 12, expiry: 15), speed: 72)
    let delta = try #require(TripInterval.between(early, late))
    #expect(delta.observedSeconds == 3)
    #expect(delta.fuelCoveredSeconds == 2)
    #expect(delta.pairedCoveredSeconds == 2)
    #expect(abs((delta.litres ?? 0) - 0.003) < 1e-12)
    #expect(abs((delta.pairedKm ?? 0) - 0.030) < 1e-12)
    #expect(abs((delta.distanceKm ?? 0) - 0.045) < 1e-12)

    let coherent = frame(13, rate: density(7.2, sample: 11, expiry: 14))
    let fullyCovered = try #require(TripInterval.between(early, coherent))
    #expect(fullyCovered.fuelCoveredSeconds == 3)
    #expect(fullyCovered.litres.map { $0 > 0.005 && $0 < 0.006 } == true)
    #expect(TripInterval.between(early, frame(14))?.fuelCoveredSeconds == 0)
}

@Test func changedLoadAndLossOfKnownLambdaRequireFreshEvidence() {
    let old: [DriveSignal: DriveReading] = [
        .map: measured(.map, 88, 10), .rpm: measured(.rpm, 2400, 10),
        .intake: measured(.intake, 32, 10), .fuelStatus: measured(.fuelStatus, 2, 10, bytes: [2, 0]),
        .commandedLambda: measured(.commandedLambda, 1, 10),
        .speed: measured(.speed, 52, 10),
    ]
    var inputs = old
    inputs[.rpm] = measured(.rpm, 850, 11.25)
    #expect(SpeedDensity.evaluate(readings: inputs, at: 11.3, targetProfile: true, previousReadings: old)
        .reason == .fuelInputsTransition)
    inputs[.map] = measured(.map, 28, 11.4)
    inputs[.speed] = measured(.speed, 14, 12.1)
    let speedAfterTransition = SpeedDensity.evaluate(readings: inputs, at: 12.15, targetProfile: true,
                                                      previousReadings: old)
    #expect(speedAfterTransition.rate != nil)
    #expect(speedAfterTransition.coherentSpeed == nil)
    inputs[.speed] = measured(.speed, 14, 11.5)
    #expect(SpeedDensity.evaluate(readings: inputs, at: 11.5, targetProfile: true, previousReadings: old)
        .coherentSpeed != nil)

    inputs[.commandedLambda] = measured(.commandedLambda, 0.85, 10)
    inputs[.map] = measured(.map, 28, 22.02)
    inputs[.rpm] = measured(.rpm, 850, 22.01)
    inputs[.fuelStatus] = measured(.fuelStatus, 2, 22.0, bytes: [2, 0])
    let missing = SpeedDensity.evaluate(readings: inputs, at: 22.05, targetProfile: true,
                                        commandedLambdaAvailable: true)
    #expect(missing.reason == .inputsUnavailable)
    #expect(missing.affectedSignals == [.commandedLambda])
    inputs[.commandedLambda] = measured(.commandedLambda, 1, 22.07)
    #expect(SpeedDensity.evaluate(readings: inputs, at: 22.1, targetProfile: true,
                                  commandedLambdaAvailable: true).rate != nil)
    inputs.removeValue(forKey: .commandedLambda)
    #expect(SpeedDensity.evaluate(readings: inputs, at: 22.1, targetProfile: true,
                                  commandedLambdaAvailable: false).rate != nil)
}

@Test func clockDiscontinuityRetainsMonotonicCountersUnderSeparateQuality() async throws {
    let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    let archive = TelemetryArchive(url: path.appending(path: "history.sqlite"))
    let owner = UUID()
    for (time, utc) in [(1.0, 100.0), (3, 102), (5, 50), (7, 52)] {
        _ = try await archive.record(owner: owner, frame: frame(time, utc))
    }
    let usage = try await archive.maintenanceUsageDetail(after: Date(timeIntervalSince1970: 98))
    #expect(usage.observedSeconds == 2)
    #expect(usage.undatedObservedSeconds == 4)
    #expect(try await archive.recentTrips().first?.observedEngineSeconds == 6)
    let later = try await archive.maintenanceUsageDetail(after: Date(timeIntervalSince1970: 104))
    #expect(later.observedSeconds == nil)
    #expect(later.undatedObservedSeconds == 4)
}

@Test func saturatedAndDiscontinuousRuntimeCannotSplitAnEnginePeriod() {
    func counter(_ value: Double, _ time: Double) -> DriveReading { measured(.runTime, value, time) }
    func rpm(_ time: Double) -> DriveReading { measured(.rpm, 850, time) }
    var tracker = EngineStartTracker()
    let update10 = tracker.update(runtime: counter(65530, 10), rpm: rpm(10), at: 10)
    #expect(!update10)
    let update15 = tracker.update(runtime: counter(65535, 15), rpm: rpm(15), at: 15)
    #expect(!update15)
    #expect(tracker.boundary == .uncertain)
    let update20 = tracker.update(runtime: counter(2, 20), rpm: rpm(20), at: 20)
    #expect(!update20)
    #expect(tracker.estimate == nil)
    let update26 = tracker.update(runtime: counter(8, 26), rpm: rpm(26), at: 26)
    #expect(!update26)
    #expect(tracker.estimate == nil)
    let update30 = tracker.update(runtime: counter(2, 30), rpm: rpm(30), at: 30)
    #expect(!update30 && tracker.boundary == .uncertain)
    let update34 = tracker.update(runtime: counter(6, 34), rpm: rpm(34), at: 34)
    #expect(update34 && tracker.boundary == .restart)
    #expect(tracker.estimate?.timeIntervalSince1970 == 28)
}

@Test func calibrationRejectsNinetyAndNinetyFivePercentAndInvalidatesSavedRevisions() async throws {
    let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    let url = path.appending(path: "history.sqlite")
    let archive = TelemetryArchive(url: url)
    func purchase(_ time: Double, _ km: Double, _ amount: Double, full: Bool) -> MaintenanceFill {
        .init(date: .init(Date(timeIntervalSince1970: time)), odometer: .init(km), litres: amount, fullTank: full)
    }
    let start = purchase(50, 1000, 20, full: true)
    var middle = purchase(125, 1005, 3, full: false)
    let finish = purchase(500, 1050, 7, full: true)
    for entry in [start, middle, finish] { _ = try await archive.applyMaintenance(.saveFill(entry)) }
    let db = try DriveSQL(url: url)
    try db.execute("""
        INSERT INTO trip(id,owner,started_utc,last_utc,engine_start_utc,finish) VALUES(1,'a',130,230,130,'engine_stopped');
        INSERT INTO frame(trip_id,utc,elapsed,observed,km,base_litres,litres,paired_km,paired_litres,idle,discontinuous,
                          fuel_method,fuel_covered_seconds,fuel_paired_seconds)
        VALUES(1,230,100,100,50,9,9,50,9,0,0,'\(SpeedDensity.modelKey)',90,90);
        """)
    for coverage in [90.0, 95] {
        try db.run("UPDATE frame SET fuel_covered_seconds=?,fuel_paired_seconds=?", [.real(coverage), .real(coverage)])
        await #expect(throws: FuelCalibrationError.coverage) {
            try await archive.calibrateFromJournal(startID: start.id, endID: finish.id, attestsCoverage: true)
        }
        #expect(try await archive.calibration().factor == 1)
    }
    try db.execute("UPDATE frame SET fuel_covered_seconds=100,fuel_paired_seconds=100,base_litres=10,litres=10,paired_litres=10")
    let result = try await archive.calibrateFromJournal(startID: start.id, endID: finish.id, attestsCoverage: true)
    #expect(result.factor == 1 && result.matchedFills == 1)
    _ = try await archive.applyMaintenance(.saveFill(middle))
    #expect(try await archive.calibration().matchedFills == 1)
    #expect(try db.scalar("""
        SELECT COUNT(*) FROM fuel_calibration_source s JOIN fuel_calibration_audit a ON a.id=s.audit_id
        WHERE a.decision='accepted' AND s.revision=1
        """) == 3)
    #expect(try db.scalar("SELECT COUNT(*) FROM fuel_calibration_audit WHERE decision='insufficient_paired_fuel_coverage'") == 2)
    middle.litres = 4
    _ = try await archive.applyMaintenance(.saveFill(middle))
    let opened = TelemetryArchive(url: url)
    let invalidated = try await opened.calibration()
    #expect(invalidated.matchedFills == 0)
    #expect(try db.scalar("SELECT COUNT(*) FROM fuel_calibration_audit WHERE decision='purchase_changed'") == 1)
    let edited = try await opened.calibrateFromJournal(startID: start.id, endID: finish.id, attestsCoverage: true)
    #expect(edited.factor == 1.1)
    _ = try await opened.applyMaintenance(.deleteFill(middle.id))
    #expect(try await opened.calibration().matchedFills == 0)
    #expect(try db.scalar("SELECT COUNT(*) FROM fuel_calibration_audit WHERE decision='purchase_deleted'") == 1)
    #expect(try await opened.trip(id: 1)?.litres == 10)
}

@Test func fuelPurchasesRejectStalePriceAndKeepExplicitlyConfirmedSeparatePayments() throws {
    #expect(FuelPurchase(litres: 50, priceMinor: 6000, totalMinor: 240_000) == nil)
    #expect(FuelPurchase(litres: 2.5, priceMinor: 101, totalMinor: nil)?.totalMinor == 253)
    #expect(FuelPurchase(litres: 50, priceMinor: 6000, totalMinor: nil)?.derivedField == .total)
    func purchase(_ time: Double, _ km: Double?, _ amount: Double, full: Bool) -> MaintenanceFill {
        .init(date: .init(Date(timeIntervalSince1970: time)), odometer: km.map { .init($0) } ?? .init(),
              litres: amount, fullTank: full)
    }
    let start = purchase(1000, 100, 15, full: true)
    let middle = purchase(3000, nil, 20, full: false)
    let end = purchase(5000, 200, 30, full: true)
    var duplicate = purchase(3000.2, nil, 20, full: false)
    var ledger = MaintenanceLedger(fills: [start, middle, end])
    #expect(ledger.fuelIntervals.first?.litres == 50)
    #expect(throws: MaintenanceValidationError.possibleDuplicateFuelPurchase) { try ledger.apply(.saveFill(duplicate)) }
    #expect(MaintenanceLedger(fills: [start, middle, duplicate, end]).fuelIntervals.isEmpty)
    duplicate.independentPurchaseConfirmed = true
    try ledger.apply(.saveFill(duplicate))
    #expect(ledger.fuelIntervals.first?.litres == 70)
    try ledger.apply(.saveFill(duplicate))
    #expect(ledger.fuelIntervals.first?.litres == 70)
}
