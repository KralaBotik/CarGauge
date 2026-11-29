import Foundation
import Testing
@testable import CarGaugeCore

@Test func chartAndReportSnapshotsKeepLiveTripAndBoundPoints() async throws {
    let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    let url = path.appending(path: "history.sqlite")
    let archive = TelemetryArchive(url: url)
    let owner = UUID()
    let time = Date(timeIntervalSince1970: 300)
    let trip = try #require(await archive.record(owner: owner, frame: .init(timestamp: time, monotonic: 0,
        readings: [.init(signal: .coolant, value: 90, bytes: [130], timestamp: time, monotonic: 0)],
        rpm: 850, speed: 0, fuel: nil)))
    let db = try DriveSQL(url: url)
    let statement = """
        WITH RECURSIVE n(x) AS(SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<1500)
        INSERT INTO frame(trip_id,utc,elapsed,observed,idle,discontinuous)
        SELECT ?,300+x,x,1,0,CASE WHEN x=700 THEN 1 ELSE 0 END FROM n
        """
    try db.run(statement, [.integer(trip)])
    try db.run("""
        INSERT INTO reading(frame_id,signal,utc,offset,value,quality,bytes)
        SELECT id,5,utc,0,CASE WHEN elapsed=702 THEN 119 ELSE 91 END,'received','FF112233'
        FROM frame WHERE trip_id=? AND elapsed>0
        """, [.integer(trip)])

    let chart = try #require(await archive.detailForDisplay(tripID: trip, channels: [.coolant]))
    let points = try #require(chart.plot.series[.coolant])
    #expect(points.count <= 964)
    #expect(points.map(\.value).max() == 119)
    #expect(Set(points.map(\.segment)).count >= 2)
    #expect(try await archive.trip(id: trip)?.finishReason == nil)

    let file = path.appending(path: "report.csv")
    try await archive.writeVehicleReport(scope: .trip(trip), format: .csv, to: file)
    let csv = try String(contentsOf: file, encoding: .utf8)
    #expect(csv.components(separatedBy: "\n").count == 3004)
    #expect(!csv.contains("FF112233"))
    let privateCSV = String(decoding: try await archive.vehicleReport(scope: .trip(trip), format: .csv, includePrivate: true), as: UTF8.self)
    #expect(privateCSV.contains("FF112233"))
    let text = String(decoding: try await archive.vehicleReport(scope: .trip(trip), format: .txt), as: UTF8.self)
    #expect(text.contains("Поездка"))
    await #expect(throws: DriveSQL.Failure.self) {
        try await archive.vehicleReport(scope: .trip(trip + 100), format: .csv)
    }
}

@Test func criticalDetectionSurvivesLockedSQLiteAndIncompleteReplySequence() async throws {
    let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    let url = path.appending(path: "history.sqlite")
    let archive = TelemetryArchive(url: url)
    let owner = UUID()
    let origin = Date(timeIntervalSince1970: 900)
    func reading(_ temperature: Double, second: Double) -> DriveReading {
        .init(signal: .coolant, value: temperature, bytes: [UInt8(temperature + 40)],
              timestamp: origin + second, monotonic: second)
    }
    _ = try await archive.record(owner: owner, frame: .init(timestamp: origin, monotonic: 0,
        readings: [reading(92, second: 0)], rpm: 850, speed: 0, fuel: nil))
    let blocker = try DriveSQL(url: url)
    try blocker.execute("BEGIN IMMEDIATE")
    defer { try? blocker.execute("ROLLBACK") }

    var monitoring = MonitoringEngine()
    let high = reading(119, second: 1)
    let event = monitoring.observeCoolant(.init(timestamp: high.timestamp, monotonic: 1, readings: [.coolant: high]))
    #expect(event.contains { $0.ruleID == "coolant.critical" && $0.tripID == nil })
    await #expect(throws: DriveSQL.Failure.self) {
        _ = try await archive.record(owner: owner, frame: .init(timestamp: high.timestamp,
            monotonic: 1, readings: [high], rpm: 850, speed: 0, fuel: nil))
    }
    #expect(monitoring.evaluate(.init(timestamp: origin + 12, monotonic: 12, readings: [:])).events.isEmpty)
    #expect(monitoring.checkpoint.openIssues.contains { $0.ruleID == "coolant.critical" })
}

@Test func importedIntegerKeyAtSQLiteLimitDoesNotTrapDuringCalibrationReset() async throws {
    let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    let url = path.appending(path: "history.sqlite")
    let archive = TelemetryArchive(url: url)
    _ = try await archive.calibration()
    let db = try DriveSQL(url: url)
    try db.run("""
        INSERT INTO fill(id,start_utc,end_utc,km,litres,base_litres,engine_seconds,fuel_seconds,paired_km)
        VALUES(?,0,1,300,32,30,100,100,300)
        """, [.integer(.max)])
    let reset = try await archive.resetCalibration()
    #expect(reset.factor == 1)
    #expect(try db.integer("SELECT id FROM fill") == .max)
}
