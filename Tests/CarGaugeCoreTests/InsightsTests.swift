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
