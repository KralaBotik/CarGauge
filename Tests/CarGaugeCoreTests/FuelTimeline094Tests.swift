import Foundation
import Testing
@testable import CarGaugeCore

private func sensor(_ signal: DriveSignal, _ value: Double, at t: Double, bytes: [UInt8] = []) -> DriveReading {
    .init(signal: signal, value: value, bytes: bytes, timestamp: .init(timeIntervalSince1970: 1000 + t), monotonic: t)
}

@Test func loopTransitionRejectsOldInputsOverSeveralFrames() {
    let initial: [DriveSignal: DriveReading] = [
        .rpm: sensor(.rpm, 2200, at: 10),
        .map: sensor(.map, 88, at: 10),
        .intake: sensor(.intake, 20, at: 10),
        .fuelStatus: sensor(.fuelStatus, 1, at: 10, bytes: [1, 0]),
        .commandedLambda: sensor(.commandedLambda, 1, at: 10)
    ]
    var current = initial
    current[.fuelStatus] = sensor(.fuelStatus, 2, at: 10.5, bytes: [2, 0])
    var previous = initial
    var model = FuelModelSession()
    _ = model.evaluate(readings: initial, at: 10, targetProfile: true, commandedLambdaAvailable: true)
    for time in [10.7, 11.0, 11.3] {
        current[.rpm] = sensor(.rpm, 2200, at: time)
        let result = model.evaluate(readings: current, at: time, targetProfile: true,
                                           previousReadings: previous, commandedLambdaAvailable: true)
        #expect(result.rate == nil)
        previous = current
    }
    current[.map] = sensor(.map, 30, at: 11.2)
    #expect(model.evaluate(readings: current, at: 11.3, targetProfile: true,
                           commandedLambdaAvailable: true).rate == nil)
    current[.intake] = sensor(.intake, 20, at: 11.3)
    current[.commandedLambda] = sensor(.commandedLambda, 1, at: 11.4)
    #expect(model.evaluate(readings: current, at: 11.4, targetProfile: true,
                           commandedLambdaAvailable: true).rate != nil)
}

@Test func newFuelWindowBeginsAfterEveryRequiredObservation() {
    let inputs: [DriveSignal: DriveReading] = [
        .rpm: sensor(.rpm, 2200, at: 10),
        .map: sensor(.map, 35, at: 10.1),
        .intake: sensor(.intake, 20, at: 10.3),
        .fuelStatus: sensor(.fuelStatus, 2, at: 10.5, bytes: [2, 0]),
        .commandedLambda: sensor(.commandedLambda, 1, at: 10.8)
    ]
    let rate = SpeedDensity.evaluate(readings: inputs, at: 10.9, targetProfile: true,
                                     commandedLambdaAvailable: true).rate
    #expect(rate?.provenance?.sampledAt == 10.8)
}

@Test func fullRecordCoverageCountsUnobservedTimeOutsideTheEngineDenominator() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = TelemetryArchive(url: root.appending(path: "test.sqlite3"))
    let owner = UUID()
    for t in [0.0, 1.0, 20.0] {
        let rate = t < 2 ? FuelRate(litresPerHour: 3.6, baseLitresPerHour: 3.6, calibration: 1) : nil
        _ = try await archive.record(owner: owner,
            frame: .init(timestamp: .init(timeIntervalSince1970: 1000 + t), monotonic: t, readings: [],
                         rpm: 850, speed: 36, fuel: rate))
    }
    let trip = try #require(try await archive.recentTrips().first)
    #expect(trip.elapsedSeconds == 20)
    #expect(trip.observedEngineSeconds == 1)
    #expect(trip.fuelSeconds == 1)
    #expect(trip.fuelCoverage == 0.05)
}

@Test func stoppedTripReportsUnobservedBoundaryAndExplainsCalibrationRejection() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = TelemetryArchive(url: root.appending(path: "history.sqlite3"))
    let owner = UUID()
    func wall(_ seconds: Double) -> Date { .init(timeIntervalSince1970: 1000 + seconds) }
    let start = MaintenanceFill(date: .init(wall(0)), odometer: .init(1000), litres: 40, fullTank: true)
    let end = MaintenanceFill(date: .init(wall(30)), odometer: .init(1000.10), litres: 0.01, fullTank: true)
    _ = try await archive.applyMaintenance(.saveFill(start))
    _ = try await archive.applyMaintenance(.saveFill(end))
    for i in 10...22 {
        let time = Double(i)
        let running = i <= 20
        let rate = FuelRate(litresPerHour: 3.6, baseLitresPerHour: 3.6, calibration: 1, validUntil: time + 3,
            provenance: .init(method: .speedDensity, version: SpeedDensity.modelVersion, sampledAt: time,
                              useOfCommandedLambda: true))
        _ = try await archive.record(owner: owner, frame: .init(timestamp: wall(time), monotonic: time,
            readings: [], rpm: running ? 1800 : 0, speed: running ? 36 : 0, fuel: running ? rate : nil,
            estimatedEngineStart: wall(10)))
    }
    let reopened = TelemetryArchive(url: root.appending(path: "history.sqlite3"))
    let trip = try #require(try await reopened.recentTrips().first)
    #expect(trip.finishReason == "engine_stopped")
    #expect(trip.observedEngineSeconds == 10)
    #expect(trip.confirmedStoppedSeconds == 1)
    #expect(trip.unknownEngineSeconds == 1 && trip.unknownFuelSeconds == 1)
    #expect(trip.fuelCoverage == (10.0 / 12.0) && trip.observedFuelCoverage == 1)
    await #expect(throws: FuelCalibrationError.unobservedStop) {
        try await reopened.calibrateFromJournal(startID: start.id, endID: end.id, attestsCoverage: true)
    }
    #expect(try await reopened.calibration().matchedFills == 0)
}
