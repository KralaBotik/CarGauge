@testable import CarGaugeCore
import Foundation
import Testing

private func sample(_ signal: DriveSignal, _ value: Double?, at time: Double,
                    bytes: [UInt8] = [], quality: DriveReading.Quality = .received) -> DriveReading {
    .init(signal: signal, value: value, bytes: bytes,
          timestamp: Date(timeIntervalSince1970: 300_000 + time), monotonic: time, quality: quality)
}

@Test func fuelSurvivesAPollWithoutMAPButNeverReusesExplicitNoData() throws {
    var inputs: [DriveSignal: DriveReading] = [
        .rpm: sample(.rpm, 1800, at: 10), .map: sample(.map, 44, at: 10.27),
        .intake: sample(.intake, 32, at: 9), .fuelStatus: sample(.fuelStatus, 2, at: 9.9, bytes: [2, 0]),
        .speed: sample(.speed, 42, at: 10.1)
    ]
    let first = SpeedDensity.evaluate(readings: inputs, at: 10.45, targetProfile: true)
    let pulse = sample(.rpm, 1870, at: 11.85)
    inputs[.rpm] = pulse
    let extra = sample(.runTime, 30, at: 12.01)
    inputs[.runTime] = extra
    // The 0.9.1 capture gate produces nil even though the model inputs are still valid.
    let oldBatch = [pulse, extra]
    #expect(!oldBatch.contains { $0.signal == .map && $0.quality == .received })
    let next = SpeedDensity.evaluate(readings: inputs, at: 12.08, targetProfile: true)
    let checked = try #require(next.rate)
    #expect(checked.litresPerHour > (first.rate?.litresPerHour ?? 100))
    #expect(checked.validUntil == 13.27)
    #expect(next.coherentSpeed != nil)
    inputs[.map] = sample(.map, nil, at: 12.38, quality: .noData)
    let noData = SpeedDensity.evaluate(readings: inputs, at: 12.39, targetProfile: true)
    #expect(noData.rate == nil && noData.affectedSignals.contains(.map))
    #expect(noData.inputAges.first { $0.signal == .map }?.quality == .noData)
}

@Test func timingAndFuelModeAreIndependentAndReportedInExport() async throws {
    let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    let archive = TelemetryArchive(url: path.appending(path: "history.sqlite3"))
    var journal = FuelDiagnosticJournal()
    let owner = UUID()
    var inputs: [DriveSignal: DriveReading] = [
        .rpm: sample(.rpm, 900, at: 12.6), .map: sample(.map, 32, at: 10.1),
        .intake: sample(.intake, 27, at: 8), .fuelStatus: sample(.fuelStatus, 2, at: 11, bytes: [2, 0])
    ]
    let separated = SpeedDensity.evaluate(readings: inputs, at: 12.8, targetProfile: true)
    #expect(separated.reason == .loadSamplesSeparated)
    inputs[.map] = sample(.map, 34, at: 12.8)
    #expect(SpeedDensity.evaluate(readings: inputs, at: 13, targetProfile: true).rate != nil)
    let goodDate = Date(timeIntervalSince1970: 100)
    let firstEvent = journal.observe(SpeedDensity.evaluate(readings: inputs, at: 13, targetProfile: true),
                                     at: goodDate, monotonic: 13, background: false)
    let accepted = try #require(firstEvent)
    try await archive.saveFuelDiagnostic(accepted, owner: owner)
    inputs[.fuelStatus] = sample(.fuelStatus, 4, at: 13.8, bytes: [4, 0])
    let openLoop = SpeedDensity.evaluate(readings: inputs, at: 14.0, targetProfile: true)
    #expect(openLoop.reason == .fuelMode && openLoop.rate == nil)
    let secondEvent = journal.observe(openLoop, at: goodDate + 1, monotonic: 14, background: false)
    let rejection = try #require(secondEvent)
    #expect(rejection.lastSuccess == goodDate)
    #expect(rejection.fuelStatusBytes == [4, 0])
    let repeatedEvent = journal.observe(openLoop, at: goodDate + 2, monotonic: 15, background: false)
    #expect(repeatedEvent == nil)
    try await archive.saveFuelDiagnostic(rejection, owner: owner)
    let report = String(decoding: try await archive.fuelDiagnosticReport(), as: UTF8.self)
    #expect(report.contains("lastSuccess") && report.contains("0103") && report.contains("ageSeconds"))
    let timeout = SpeedDensity.evaluate(readings: inputs, at: 14, targetProfile: true, linkFailure: .replyTimeout)
    #expect(timeout.reason == .replyTimeout && timeout.rate == nil)
}

@Test func priorityScheduleKeepsFuelGatesUnderCommandBudgetOnJitteredTrace() {
    var plan = VehiclePollPlan()
    for page in OBDSupportPage.allCases {
        plan.record(page: page, bits: VehiclePollPlan.referenceMasks[page.base] ?? 0)
    }
    var t = 0.0
    var lastClosed: Double?
    var lastIntake: Double?
    var other = Set<DriveSignal>()
    for cycle in 0..<300 {
        let background = cycle >= 150
        let requests = plan.next(at: t, background: background)
        #expect(requests.count <= 3)
        if requests.contains(.fuelStatus) { lastClosed = t }
        if requests.contains(.intake) { lastIntake = t }
        if cycle >= 5 {
            #expect(lastClosed.map { t - $0 < 5 } == true)
            #expect(lastIntake.map { t - $0 < 25 } == true)
        }
        other.formUnion(requests)
        // Base wait plus sequential coolant/RPM, added commands, occasional ATRV and DTC.
        t += (background ? 2 : 1) + [0.23, 0.78, 0.37, 0.61, 0.18][cycle % 5]
    }
    #expect(other.contains(.ambient) && other.contains(.runTime))
}

@Test func fuelTotalsDoNotBridgeExpiredFramesOrPairUnalignedDistances() throws {
    let model = FuelRate(litresPerHour: 2, baseLitresPerHour: 2, calibration: 1, validUntil: 13)
    func frame(_ time: Double, _ paired: Bool) -> TripFrame {
        .init(timestamp: Date(timeIntervalSince1970: time), monotonic: time, readings: [],
              rpm: 800, speed: 36, fuel: model, fuelSpeedCoherent: paired)
    }
    let result = try #require(TripInterval.between(frame(10, false), frame(12, true)))
    #expect(result.litres != nil && result.distanceKm != nil && result.pairedLitres == nil)
    #expect(TripInterval.between(frame(10, true), frame(13.01, true))?.litres == nil)
}
