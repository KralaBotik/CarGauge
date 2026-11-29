@testable import CarGaugeCore
import Foundation
import Testing

@Test func serviceComparisonRejectsSparseEqualContextAndKeepsSufficientBuckets() async throws {
    let location = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: location) }
    let archive = TelemetryArchive(url: location.appending(path: "service.sqlite"))
    let pivot = 200_000.0
    func addTrip(_ start: Double, points: Int, rpm: Double) async throws {
        let owner = UUID()
        for point in 0..<points {
            let tick = Double(point)
            let now = Date(timeIntervalSince1970: start + tick)
            let samples: [(DriveSignal, Double)] = [(.rpm, rpm), (.coolant, 93), (.ambient, -1), (.load, 22)]
            let readings = samples.map { DriveReading(signal: $0.0, value: $0.1, bytes: [],
                                                       timestamp: now, monotonic: tick) }
            _ = try await archive.record(owner: owner, frame: .init(timestamp: now, monotonic: tick,
                readings: readings, rpm: rpm, speed: 0, fuel: nil))
        }
        try await archive.end(owner: owner, reason: "engine_stopped")
    }
    try await addTrip(pivot - 100, points: 1, rpm: 820)
    try await addTrip(pivot - 90, points: 1, rpm: 840)
    try await addTrip(pivot + 100, points: 1, rpm: 800)
    try await addTrip(pivot + 110, points: 1, rpm: 810)
    let date = Date(timeIntervalSince1970: pivot)
    #expect(try await archive.compareServicing(at: date, signals: [.rpm]).isEmpty)
    try await addTrip(pivot - 70, points: 5, rpm: 830)
    try await addTrip(pivot - 50, points: 6, rpm: 850)
    try await addTrip(pivot + 130, points: 7, rpm: 790)
    try await addTrip(pivot + 160, points: 5, rpm: 810)
    let comparison = try #require(await archive.compareServicing(at: date, signals: [.rpm]).first)
    #expect(comparison.beforeTrips == 2 && comparison.afterTrips == 2)
    #expect(comparison.before == 840 && comparison.after == 800)
    #expect(comparison.context.contains("-10 °C"))
}

@Test func fuelComparisonRequiresCommonCalibrationMethodAndPairedCoverage() async throws {
    let location = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: location) }
    let path = location.appending(path: "comparison.sqlite")
    let archive = TelemetryArchive(url: path)
    _ = try await archive.recentTrips()
    let db = try DriveSQL(url: path)
    func trip(_ id: Int64, factor: Double, method: String, paired: Double) throws {
        let time = Double(id) * 100
        try db.run("""
            INSERT INTO trip(id,owner,started_utc,last_utc,engine_start_utc,finish)
            VALUES(?,'test',?,?,?,'engine_stopped')
            """, [.integer(id), .real(time), .real(time + 60), .real(time)])
        try db.run("""
            INSERT INTO frame(trip_id,utc,elapsed,speed,calibration,observed,km,litres,paired_km,paired_litres,idle,discontinuous,
                fuel_covered_seconds,fuel_paired_seconds,fuel_method)
            VALUES(?,?,60,36,?,60,0.6,0.05,0.54,0.045,0,0,60,?,?)
            """, [.integer(id), .real(time + 60), .real(factor), .real(paired), .text(method)])
        try db.run("INSERT INTO reading(frame_id,signal,utc,offset,value,quality,bytes) VALUES(?,70,?,0,10,'received','32')",
                   [.integer(db.lastID), .real(time + 60)])
    }
    try trip(1, factor: 1, method: SpeedDensity.modelKey, paired: 60)
    try trip(2, factor: 1.2, method: SpeedDensity.modelKey, paired: 60)
    #expect(try await archive.comparableFuelTrips() == nil)
    try trip(3, factor: 1.2, method: FuelRate.method, paired: 60)
    #expect(try await archive.comparableFuelTrips() == nil)
    // The joint coverage is only 80%, even though both marginal coverages are 100%.
    try trip(4, factor: 1.2, method: FuelRate.method, paired: 48)
    #expect(try await archive.comparableFuelTrips() == nil)
    try trip(5, factor: 1.2, method: FuelRate.method, paired: 60)
    let comparable = try #require(await archive.comparableFuelTrips())
    #expect(comparable.older.id == 3 && comparable.newer.id == 5)
    #expect(comparable.commonCalibration == 1.2)
}
