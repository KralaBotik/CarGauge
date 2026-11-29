@testable import CarGaugeCore
import Foundation
import Testing

private func checksum(_ digest: Data) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
}

@Test func backupSha256MatchesStandardVectorsAcrossChunkBoundaries() {
    #expect(checksum(BackupDigest.bytes(Data())) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    #expect(checksum(BackupDigest.bytes(Data("abc".utf8))) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    var digest = BackupDigest()
    for size in [1, 63, 64, 65, 999_807] { digest.update(Data(repeating: 97, count: size)) }
    #expect(checksum(digest.finish()) == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
}

private struct BackupFixture {
    let parent: URL
    let defaults: UserDefaults
    let appDomain: String

    init() throws {
        let id = UUID().uuidString
        parent = FileManager.default.temporaryDirectory.appending(path: "CarGauge-backup-test-\(id)", directoryHint: .isDirectory)
        appDomain = "CarGauge-backup-test-\(id)"
        defaults = try #require(UserDefaults(suiteName: appDomain))
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    }

    func file(_ name: String) -> URL { parent.appending(path: name) }

    func clean() {
        defaults.removePersistentDomain(forName: appDomain)
        try? FileManager.default.removeItem(at: parent)
    }
}

@Test func completeBackupRoundTripPreservesWALRelationsAttachmentsAndSettings() async throws {
    let fixture = try BackupFixture()
    defer { fixture.clean() }
    let original = TelemetryArchive(url: fixture.file("old/History.sqlite3"))
    let originalMoment = Date(timeIntervalSince1970: 3_000)
    let owner = UUID()
    let temp = DriveReading(signal: .coolant, value: 95, bytes: [135], timestamp: originalMoment, monotonic: 10)
    let trip = try #require(await original.record(owner: owner, frame: .init(
        timestamp: originalMoment, monotonic: 10, readings: [temp], rpm: 800, speed: 0, fuel: nil)))
    try await original.end(owner: owner, reason: "engine_stopped")
    try await original.addEvent(kind: "test-backup-evidence", payload: "event", timestamp: originalMoment)
    let report = DiagnosticReport(startedAt: originalMoment, firstObservedCoolantAt: nil,
                                     adapterName: "iCar", adapterIdentification: "ELM327",
                                     source: .vehicle, stationaryConfirmedByUser: true)
    try await original.saveDiagnostic(report)
    let pdf = Data("%PDF-1.7 a specific receipt".utf8)
    let service = MaintenanceRecord(date: .init(originalMoment), comment: "Maintenance",
        work: [.init(componentID: "engine-oil")],
        attachments: [.init(filename: "receipt.pdf", mediaType: "application/pdf", data: pdf)])
    let purchase = MaintenanceFill(date: .init(originalMoment), odometer: .init(130_000), litres: 42,
                                   totalMinor: 230_000, fullTank: true)
    _ = try await original.applyMaintenance(.saveRecord(service))
    _ = try await original.applyMaintenance(.saveFill(purchase))
    fixture.defaults.set("dark", forKey: "appearance")
    fixture.defaults.set(false, forKey: "autoConnect")
    fixture.defaults.set(VehicleProfile.elantraHD2011G4FCManual.rawValue, forKey: "confirmedVehicleProfileID")
    fixture.defaults.set(true, forKey: "inapplicable-test-setting")
    let export = fixture.file("archive.cargauge")
    try await original.exportVehicleBackup(at: export, preferences: .init(defaults: fixture.defaults))
    fixture.defaults.set("light", forKey: "appearance")
    fixture.defaults.set(true, forKey: "autoConnect")
    fixture.defaults.removeObject(forKey: "confirmedVehicleProfileID")
    fixture.defaults.set(false, forKey: "inapplicable-test-setting")

    let newURL = fixture.file("new-container/History.sqlite3")
    let empty = TelemetryArchive(url: newURL)
    let staged = try await empty.stageVehicleBackup(from: export)
    #expect(staged.includesPreferences)
    #expect(staged.databaseVersion == 2)
    #expect(try await empty.installVehicleBackup(staged, retaining: .init(defaults: fixture.defaults)) == nil)
    await #expect(throws: VehicleBackupError.restartRequired) { _ = try await empty.recentTrips() }

    try TelemetryArchive.restorePendingPreferences(databaseAt: newURL, defaults: fixture.defaults)
    #expect(fixture.defaults.string(forKey: "appearance") == "dark")
    #expect(!fixture.defaults.bool(forKey: "autoConnect"))
    #expect(fixture.defaults.string(forKey: "confirmedVehicleProfileID") == VehicleProfile.elantraHD2011G4FCManual.rawValue)
    #expect(!fixture.defaults.bool(forKey: "inapplicable-test-setting"))
    fixture.defaults.set("light", forKey: "appearance")
    try TelemetryArchive.restorePendingPreferences(databaseAt: newURL, defaults: fixture.defaults)
    #expect(fixture.defaults.string(forKey: "appearance") == "light")

    let restored = TelemetryArchive(url: newURL)
    let ledger = try await restored.readMaintenance()
    #expect(ledger.records.first?.id == service.id && ledger.records.first?.attachments.first?.data == pdf)
    #expect(ledger.fills.first?.id == purchase.id)
    #expect(try await restored.trip(id: trip)?.id == trip)
    #expect(try await restored.lastReceived(.coolant)?.value == 95)
    #expect(try await restored.recordedSurvey(report.id.uuidString)?.id == report.id)
    let readOnly = try DriveSQL(url: newURL, readOnly: true)
    #expect(try readOnly.scalar("SELECT COUNT(*) FROM event WHERE kind='test-backup-evidence'") == 1)
    try readOnly.query("PRAGMA foreign_key_check") { _ in Issue.record("Restored relationships are invalid") }
}

@Test func backupRestoreRejectsCorruptionAndPreservesDestinationIfInterruptedBeforeCommit() async throws {
    let fixture = try BackupFixture()
    defer { fixture.clean() }
    let prefs = VehicleBackupPreferences(defaults: fixture.defaults)
    let destination = fixture.file("current/History.sqlite3")
    let current = TelemetryArchive(url: destination)
    let old = MaintenanceOdometer(odometer: .init(123_456))
    _ = try await current.applyMaintenance(.saveOdometer(old))
    let donor = TelemetryArchive(url: fixture.file("donor/History.sqlite3"))
    let next = MaintenanceOdometer(odometer: .init(234_567))
    _ = try await donor.applyMaintenance(.saveOdometer(next))
    let export = fixture.file("donor.cargauge")
    try await donor.exportVehicleBackup(at: export, preferences: prefs)
    let originalExport = try Data(contentsOf: export)
    await #expect(throws: VehicleBackupError.unsafeDestination) {
        try await current.exportVehicleBackup(at: export, preferences: prefs)
    }
    #expect(try Data(contentsOf: export) == originalExport)
    var malformed = originalExport
    let last = malformed.index(before: malformed.endIndex)
    malformed[last] ^= 1
    let invalid = fixture.file("invalid.cargauge")
    try malformed.write(to: invalid)
    await #expect(throws: VehicleBackupError.checksum) {
        _ = try await current.stageVehicleBackup(from: invalid)
    }
    #expect(try await current.readMaintenance().odometers.first?.id == old.id)

    let staged = try await current.stageVehicleBackup(from: export)
    // A staged file surviving process interruption does not change the live DB.
    #expect(FileManager.default.fileExists(atPath: staged.file.path))
    #expect(try await TelemetryArchive(url: destination).readMaintenance().odometers.first?.id == old.id)
    let rollback = try #require(await current.installVehicleBackup(staged, retaining: prefs))
    #expect(FileManager.default.fileExists(atPath: rollback.path))
    let reopened = TelemetryArchive(url: destination)
    #expect(try await reopened.readMaintenance().odometers.first?.id == next.id)
    let restorePoint = try await reopened.stageVehicleBackup(from: rollback)
    _ = try await reopened.installVehicleBackup(restorePoint, retaining: prefs)
    #expect(try await TelemetryArchive(url: destination).readMaintenance().odometers.first?.id == old.id)
}

@Test func backupRejectsExternalTriggerAndAllowsStandaloneLegacySQLite() async throws {
    let fixture = try BackupFixture()
    defer { fixture.clean() }
    let old = TelemetryArchive(url: fixture.file("old/History.sqlite3"))
    let raw = fixture.file("legacy.sqlite3")
    _ = try await old.applyMaintenance(.saveOdometer(.init(odometer: .init(98_700))))
    try await old.makeBackup(at: raw)
    let output = TelemetryArchive(url: fixture.file("out/History.sqlite3"))
    let staged = try await output.stageVehicleBackup(from: raw)
    #expect(!staged.includesPreferences)
    await output.discardStagedVehicleBackup(staged)
    do {
        let candidate = try DriveSQL(url: raw)
        try candidate.execute("""
            CREATE TRIGGER imported_behavior AFTER INSERT ON event BEGIN
                DELETE FROM maintenance_entry;
            END;
            """)
    }
    await #expect(throws: VehicleBackupError.invalidDatabase) {
        _ = try await output.stageVehicleBackup(from: raw)
    }
    #expect(!FileManager.default.fileExists(atPath: fixture.file("out/History.sqlite3").path))
}

@Test func restoreRejectsLookalikeAdditiveTableBeforeTouchingTheLiveDatabase() async throws {
    let fixture = try BackupFixture()
    defer { fixture.clean() }
    let liveURL = fixture.file("live/History.sqlite3")
    let archive = TelemetryArchive(url: liveURL)
    let original = MaintenanceOdometer(odometer: .init(95_430))
    _ = try await archive.applyMaintenance(.saveOdometer(original))
    let legacy = fixture.file("edited-legacy.sqlite3")
    do {
        let db = try DriveSQL(url: legacy)
        try db.execute(TelemetryArchive.schemaV1)
        try db.execute(TelemetryArchive.healthSchema)
        try db.execute("PRAGMA user_version=2")
        try db.execute("CREATE TABLE fuel_calibration_audit(id INTEGER PRIMARY KEY)")
    }
    await #expect(throws: VehicleBackupError.invalidDatabase) {
        _ = try await archive.stageVehicleBackup(from: legacy)
    }
    #expect(try await archive.readMaintenance().odometers.first?.id == original.id)
    #expect(try await TelemetryArchive(url: liveURL).readMaintenance().odometers.first?.id == original.id)
}

@Test func legacyV2WithoutAdditiveTablesMigratesBeforeInstalling() async throws {
    let fixture = try BackupFixture()
    defer { fixture.clean() }
    let legacy = fixture.file("pre093.sqlite3")
    let known = MaintenanceOdometer(odometer: .init(135_140))
    do {
        let db = try DriveSQL(url: legacy)
        try db.execute(TelemetryArchive.schemaV1)
        try db.execute(TelemetryArchive.healthSchema)
        try db.execute("PRAGMA user_version=2")
        try db.run("INSERT INTO maintenance_entry(kind,id,utc,payload) VALUES('odometer',?,?,?)",
                   [.text(known.id.uuidString), .time(known.date), .blob(try JSONEncoder().encode(known))])
    }
    let destination = fixture.file("out/history.sqlite3")
    let archive = TelemetryArchive(url: destination)
    let staged = try await archive.stageVehicleBackup(from: legacy)
    _ = try await archive.installVehicleBackup(staged, retaining: .init(defaults: fixture.defaults))
    #expect(try await TelemetryArchive(url: destination).readMaintenance().odometers.first?.id == known.id)
    let snapshot = try DriveSQL(url: destination, readOnly: true)
    #expect(try snapshot.scalar("SELECT COUNT(*) FROM fuel_calibration_audit") == 0)
}

@Test func backupIncludesHealthyAndQuarantinedLegacyReportsAfterRepeatedReconciliation() async throws {
    let fixture = try BackupFixture()
    defer { fixture.clean() }
    let journalPath = fixture.file("diagnostics")
    let store = DiagnosticLocalStore(directory: journalPath)
    let archive = TelemetryArchive(url: fixture.file("history.sqlite3"))
    let legacy = DiagnosticReport(startedAt: .init(timeIntervalSince1970: 100), firstObservedCoolantAt: nil,
                                  adapterName: "iCar", adapterIdentification: nil, source: .vehicle,
                                  stationaryConfirmedByUser: true)
    try await store.save(legacy)
    let id = UUID()
    let bad = Data([0xFF, 0, 0xAF, 0x99])
    try bad.write(to: journalPath.appending(path: id.uuidString + ".json"))
    try await store.reconcile(into: archive)
    try await store.reconcile(into: archive)
    let export = fixture.file("report.cargauge")
    let prefs = VehicleBackupPreferences(defaults: fixture.defaults)
    let later = DiagnosticReport(startedAt: .init(timeIntervalSince1970: 200), firstObservedCoolantAt: nil,
                                 adapterName: "iCar", adapterIdentification: nil, source: .vehicle,
                                 stationaryConfirmedByUser: true)
    try await store.save(later)
    try await store.createBackup(in: archive, at: export, preferences: prefs)
    let destination = fixture.file("new/History.sqlite3")
    let fresh = TelemetryArchive(url: destination)
    let staged = try await fresh.stageVehicleBackup(from: export)
    _ = try await fresh.installVehicleBackup(staged, retaining: prefs)
    let reopened = TelemetryArchive(url: destination)
    #expect(try await reopened.recordedSurvey(legacy.id.uuidString)?.id == legacy.id)
    #expect(try await reopened.recordedSurvey(later.id.uuidString)?.id == later.id)
    let issues = try await reopened.recoveryIssues().filter { $0.reference.hasPrefix(id.uuidString + "/") }
    let issue = try #require(issues.first)
    #expect(issues.count == 1)
    #expect(try await reopened.quarantinedDiagnostic(reference: issue.reference) == bad)
    let db = try DriveSQL(url: destination, readOnly: true)
    #expect(try db.scalar("SELECT COUNT(*) FROM diagnostic_receipt") == 2)
}

@Test func restoreBusinessLogicRejectsAnActiveRecordingEvenWithAValidStagedFile() async throws {
    let fixture = try BackupFixture()
    defer { fixture.clean() }
    let archive = TelemetryArchive(url: fixture.file("live/history.sqlite3"))
    let owner = UUID()
    let trip = try #require(try await archive.record(owner: owner, frame: .init(timestamp: .now,
        monotonic: 10, readings: [], rpm: 800, speed: 0, fuel: nil)))
    let file = fixture.file("same-data.cargauge")
    let prefs = VehicleBackupPreferences(defaults: fixture.defaults)
    try await archive.exportVehicleBackup(at: file, preferences: prefs)
    let staged = try await archive.stageVehicleBackup(from: file)
    var rejected = false
    do { _ = try await archive.installVehicleBackup(staged, retaining: prefs) }
    catch VehicleBackupError.activeSession { rejected = true }
    #expect(rejected)
    #expect(try await archive.trip(id: trip)?.finishReason == nil)
    #expect(FileManager.default.fileExists(atPath: staged.file.path))
}
