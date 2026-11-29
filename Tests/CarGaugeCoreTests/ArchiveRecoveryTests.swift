@testable import CarGaugeCore
import Foundation
import Testing

@Test func migrationRetainsUnrecognizedDiagnosticPayloadAndOrphanAttachment() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(path: "legacy.sqlite3")
    let bytes = Data([1, 2, 3, 4])
    do {
        let older = try DriveSQL(url: file)
        try older.execute(TelemetryArchive.schemaV1)
        try older.execute(TelemetryArchive.healthSchema)
        try older.execute("PRAGMA user_version=2")
        try older.run("""
            INSERT INTO event(id,utc,kind,payload) VALUES(1,100,'manual_survey',?)
            """, [.text("{\"old_schema\":42}")])
        try older.run("""
            INSERT INTO maintenance_attachment(record,id,name,media_type,bytes) VALUES('missing','photo','test.pdf','application/pdf',?)
            """, [.blob(bytes)])
    }
    let archive = TelemetryArchive(url: file)
    let issues = try await archive.recoveryIssues()
    #expect(issues.map(\.kind) == ["legacy_diagnostic_json", "orphan_attachment"])
    #expect(issues.first?.reference == "1")
    let db = try DriveSQL(url: file)
    var saved: Data?
    try db.query("SELECT bytes FROM archive_attachment_quarantine WHERE record='missing'") {
        saved = DriveSQL.data($0, 0)
    }
    #expect(saved == bytes)
    var raw: String?
    try db.query("SELECT payload FROM event WHERE id=1") { raw = DriveSQL.string($0, 0) }
    #expect(raw == "{\"old_schema\":42}")
    #expect(try db.scalar("PRAGMA user_version") == 2)
    #expect(try db.scalar("SELECT COUNT(*) FROM maintenance_attachment") == 0)
    try db.execute("PRAGMA foreign_keys=ON")
    #expect(throws: DriveSQL.Failure.self) {
        try db.run("""
            INSERT INTO maintenance_attachment(record,id,name,media_type,bytes) VALUES('new-missing','photo','test.pdf','application/pdf',?)
            """, [.blob(bytes)])
    }
}

@Test func malformedMaintenanceEntryDoesNotHideOrPreventHealthyWrites() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appending(path: "user.sqlite3")
    let archive = TelemetryArchive(url: file)
    let initial = MaintenanceOdometer(odometer: .init(123_456))
    _ = try await archive.applyMaintenance(.saveOdometer(initial))
    let id = UUID()
    let corrupted = Data("{\"incompatible\":true}".utf8)
    let db = try DriveSQL(url: file)
    try db.run("INSERT INTO maintenance_entry(kind,id,payload) VALUES('odometer',?,?)",
               [.text(id.uuidString), .blob(corrupted)])
    let repaired = try await archive.applyMaintenance(.saveOdometer(.init(odometer: .init(124_000))))
    #expect(repaired.odometers.count == 2)
    #expect(repaired.unavailableRows == [.init(kind: "odometer", reference: id.uuidString)])
    await #expect(throws: DriveSQL.Failure.self) {
        _ = try await archive.applyMaintenance(.saveOdometer(.init(id: id, odometer: .init(125_000))))
    }
    var saved: Data?
    try db.query("SELECT payload FROM maintenance_entry WHERE id=?", [.text(id.uuidString)]) {
        saved = DriveSQL.data($0, 0)
    }
    #expect(saved == corrupted)
}

@Test func managementWithoutAttachmentsKeepsSizeAndLoadsOnlySelectedWork() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = TelemetryArchive(url: directory.appending(path: "history.sqlite3"))
    let work = MaintenanceRecord(work: [.init(componentID: "engine-oil")],
                                 attachments: [.init(filename: "a.pdf", mediaType: "application/pdf", data: Data(repeating: 32, count: 1024))])
    let other = MaintenanceRecord(work: [.init(componentID: "cabin-filter")],
                                  attachments: [.init(filename: "b.pdf", mediaType: "application/pdf", data: Data(repeating: 33, count: 512))])
    _ = try await archive.applyMaintenance(.saveRecord(work))
    _ = try await archive.applyMaintenance(.saveRecord(other))
    let result = try await archive.applyMaintenance(.saveOdometer(.init(odometer: .init(123_456))))
    #expect(result.attachmentBytes == 1536)
    #expect(result.records.allSatisfy { $0.attachments.isEmpty })
    let selected = try #require(await archive.maintenanceRecord(id: work.id))
    #expect(selected.attachments.first?.data == work.attachments.first?.data)
}

@Test func tripHistoryRefreshKeepsAllVisibleRowsAcrossPageBoundary() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = TelemetryArchive(url: directory.appending(path: "history.sqlite3"))
    func insertTrips(_ ordinals: Range<Int>) async throws {
        for i in ordinals {
            let time = Double(i * 60)
            let owner = UUID()
            _ = try await archive.record(owner: owner, frame: .init(
                timestamp: Date(timeIntervalSince1970: time), monotonic: time,
                readings: [], rpm: 800, speed: 0, fuel: nil))
            try await archive.end(owner: owner, reason: "engine_stopped")
        }
    }
    try await insertTrips(0..<50)
    let first = try await archive.recentTrips(limit: 25)
    let second = try await archive.recentTrips(before: first.last?.id, limit: 5)
    try await insertTrips(50..<53)
    let refreshed = try await archive.recentTrips(limit: 25)
    let result = TripHistoryPages.merge(existing: first + second, with: refreshed)
    #expect(result.map(\.id) == (Int64(21)...53).reversed().map { $0 })
    #expect(try await archive.recentTrips(before: result.last?.id, limit: 1).first?.id == 20)
}

@Test func incompatibleAttachmentCannotBeOverwrittenByWorkEditor() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appending(path: "history.sqlite3")
    let archive = TelemetryArchive(url: file)
    let record = MaintenanceRecord(work: [.init(componentID: "engine-oil")])
    _ = try await archive.applyMaintenance(.saveRecord(record))
    let db = try DriveSQL(url: file)
    let bytes = Data([1, 2, 3, 4])
    try db.run("""
        INSERT INTO maintenance_attachment(record,id,name,media_type,bytes) VALUES(?,'non-uuid','receipt.pdf','application/pdf',?)
        """, [.text(record.id.uuidString), .blob(bytes)])
    await #expect(throws: DriveSQL.Failure.self) {
        _ = try await archive.maintenanceRecord(id: record.id)
    }
    var changed = record
    changed.comment = "Attempting to update a work with a malformed attachment"
    let draft = changed
    await #expect(throws: DriveSQL.Failure.self) {
        _ = try await archive.applyMaintenance(.saveRecord(draft))
    }
    var retained: Data?
    try db.query("SELECT bytes FROM maintenance_attachment WHERE id='non-uuid'") { retained = DriveSQL.data($0, 0) }
    #expect(retained == bytes)
    #expect(try await archive.readMaintenance().records.first?.comment == "")
}
