import Foundation
import Testing
@testable import CarGaugeCore

private func freshPath() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("CarPlayJournal-\(UUID().uuidString)")
}

@Test func journalPersistsAcrossRestartAndExportsOnlyChosenPeriod() async throws {
    let path = freshPath()
    defer { try? FileManager.default.removeItem(at: path) }
    let date = Date(timeIntervalSince1970: 231_000.125)
    let owner = UUID()
    let journal = CarPlayDiagnosticJournal(directory: path, appVersion: "0.9.1 (16)", osVersion: "26.5.1")
    await journal.record(.foreground, session: owner, at: date - 2)
    await journal.record(.obdTimeout, session: owner, at: date, command: "0105", reason: .timeout,
                         code: 4, sampleDate: date - 1, source: .vehicle)
    await journal.record(.obdError, session: owner, at: date + 2, command: "SECRET RAW 4105123456")
    await journal.record(.activityPublished, session: owner, at: date + 3, publication: 19)
    try await journal.markIncident(session: owner, at: date + 4)

    let reopened = CarPlayDiagnosticJournal(directory: path, appVersion: "later", osVersion: "later")
    let report = try await reopened.report(from: date, through: date + 4)
    #expect(report.events.map(\.kind) == [.obdTimeout, .obdError, .activityPublished, .incident])
    let first = try #require(report.events.first)
    #expect(first.date == date && first.sampleDate == date - 1)
    #expect(first.command == "0105" && first.reason == .timeout && first.code == 4)
    #expect(first.appVersion == "0.9.1 (16)" && first.osVersion == "26.5.1" && first.session == owner)
    #expect(first.source == .vehicle)
    #expect(report.events[1].command == nil)
    #expect(report.events[2].publication == 19)
    let json = String(decoding: try await reopened.export(from: date, through: date + 4), as: UTF8.self)
    #expect(!json.contains("SECRET"))
    #expect(json.contains("schemaVersion") && json.contains("231000125"))
}

@Test func journalRotationBoundsFilesAndKeepsRecentIncidentAfterReopen() async throws {
    let path = freshPath()
    defer { try? FileManager.default.removeItem(at: path) }
    let journal = CarPlayDiagnosticJournal(directory: path, appVersion: "0.9.1", osVersion: "26.5",
                                           maximumFileBytes: 512, maximumFiles: 2)
    let owner = UUID()
    let start = Date(timeIntervalSince1970: 15_000)
    for index in 0..<18 {
        await journal.record(.activityPublished, session: owner, at: start + Double(index),
                             publication: UInt64(index))
    }
    try await journal.markIncident(session: owner, at: start + 18)
    let files = try FileManager.default.contentsOfDirectory(at: path, includingPropertiesForKeys: [])
    #expect(files.count == 2)
    for file in files { #expect(try Data(contentsOf: file).count <= 512) }

    let next = CarPlayDiagnosticJournal(directory: path, appVersion: "0.9.1", osVersion: "26.6",
                                        maximumFileBytes: 512, maximumFiles: 2)
    let report = try await next.report(from: start, through: start + 30)
    #expect(report.events.count >= 2 && report.events.count < 19)
    #expect(!report.events.contains { $0.publication == 0 })
    #expect(report.events.contains { $0.publication == 17 })
    #expect(report.events.last?.kind == .incident)
}

@Test func journalSamplesTelemetryWithoutSuppressingIdenticalMeasurementsInNewSession() async throws {
    let path = freshPath()
    defer { try? FileManager.default.removeItem(at: path) }
    let journal = CarPlayDiagnosticJournal(directory: path, appVersion: "0.9.1", osVersion: "26.5")
    let now = Date(timeIntervalSince1970: 904)
    let first = UUID()
    let second = UUID()
    for index in 0..<15 {
        await journal.record(.telemetry, session: first, at: now + Double(index) / 10,
                             sampleDate: now + Double(index) / 10, temperature: .normal, fuelCurrent: true)
    }
    await journal.record(.telemetry, session: second, at: now + 2, sampleDate: now + 2,
                         temperature: .normal, fuelCurrent: true)
    await journal.record(.background, session: second, at: now + 3)
    let reopened = CarPlayDiagnosticJournal(directory: path, appVersion: "0.9.1", osVersion: "26.5")
    let report = try await reopened.report(from: now, through: now + 3)
    #expect(report.events.map(\.kind) == [.telemetry, .telemetry, .background])
    #expect(report.events.map(\.session) == [first, second, second])
    #expect(report.events[0].sampleDate == now && report.events[1].sampleDate == now + 2)
}

@Test func journalIsolatesPartialTailAndKeepsWritingAfterRelaunch() async throws {
    let path = freshPath()
    defer { try? FileManager.default.removeItem(at: path) }
    let now = Date(timeIntervalSince1970: 914)
    let owner = UUID()
    let journal = CarPlayDiagnosticJournal(directory: path, appVersion: "0.9.1", osVersion: "26.5")
    await journal.record(.background, session: owner, at: now)
    let file = path.appendingPathComponent("CarPlay-0.ndjson")
    let writer = try FileHandle(forWritingTo: file)
    try writer.seekToEnd()
    try writer.write(contentsOf: Data("{\"interrupted\"".utf8))
    try writer.close()

    let reopened = CarPlayDiagnosticJournal(directory: path, appVersion: "0.9.1", osVersion: "26.5")
    try await reopened.markIncident(session: owner, at: now + 1)
    let report = try await reopened.report(from: now, through: now + 1)
    #expect(report.events.map(\.kind) == [.background, .incident])
}

@Test func journalBoundsPendingMemoryAndReportsDiscardedEventsAfterWriteFailure() async throws {
    let path = freshPath()
    defer { try? FileManager.default.removeItem(at: path) }
    try Data("obstruction".utf8).write(to: path)
    let owner = UUID()
    let start = Date(timeIntervalSince1970: 15_000)
    let journal = CarPlayDiagnosticJournal(directory: path, appVersion: "0.9.1", osVersion: "26.5")
    for index in 0..<90 {
        await journal.record(.activityPublished, session: owner, at: start + Double(index),
                             publication: UInt64(index))
    }
    try FileManager.default.removeItem(at: path)
    let report = try await journal.report(from: start, through: start + 100)
    #expect(report.events.count == 64 && report.droppedPendingEventsSinceLaunch == 26)
    #expect(report.events.first?.publication == 26 && report.events.last?.publication == 89)
}
