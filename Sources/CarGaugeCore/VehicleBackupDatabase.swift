import CSQLite
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

enum VehicleBackupDatabase {
    private static let preferenceKey = "restore.pending-preferences-v1"

    private struct SchemaObject: Equatable {
        let kind: String
        let table: String
        let ddl: String
    }

    static func validate(_ file: URL, requiresCompleteSchema: Bool = false) throws -> Int {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let header = try input.read(upToCount: 20) ?? Data()
        guard header.count == 20, header[18] == 1, header[19] == 1 else {
            // A raw file in WAL mode may exclude committed pages in its sidecar.
            throw VehicleBackupError.invalidDatabase
        }
        let db = try DriveSQL(url: file, readOnly: true)
        try db.applyImportLimits()
        return try db.withBudget(.seconds(120)) {
            guard let rawVersion = try db.scalar("PRAGMA user_version"), rawVersion == 1 || rawVersion == 2 else {
                throw VehicleBackupError.incompatible
            }
            let version = Int(rawVersion)
            try verifySchema(db, version: version, requiresCompleteSchema: requiresCompleteSchema)
            var integrity = [String]()
            try db.query("PRAGMA integrity_check(1)") { row in
                if let value = DriveSQL.string(row, 0) { integrity.append(value) }
            }
            guard integrity == ["ok"] else { throw VehicleBackupError.invalidDatabase }
            try db.query("PRAGMA foreign_key_check") { _ in throw VehicleBackupError.invalidDatabase }
            try verifyLinks(db, version: version)
            return version
        }
    }

    private static func verifySchema(_ db: DriveSQL, version: Int, requiresCompleteSchema: Bool) throws {
        let actual = try schemaObjects(db)
        let current = try DriveSQL.inMemory()
        try TelemetryArchive.installSchema(current)
        let expected = try schemaObjects(current)
        if requiresCompleteSchema {
            guard version == 2, actual == expected else { throw VehicleBackupError.invalidDatabase }
            return
        }
        let previous = try DriveSQL.inMemory()
        try previous.execute(TelemetryArchive.schemaV1)
        if version == 2 { try previous.execute(TelemetryArchive.healthSchema) }
        let legacy = try schemaObjects(previous)
        // Older SQLite snapshots accept genuinely missing additive tables.
        // A same-named table/index with incompatible DDL is never migrated.
        guard Set(legacy.keys).isSubset(of: Set(actual.keys)),
              actual.allSatisfy({ name, object in legacy[name] == object || (version == 2 && expected[name] == object) })
        else { throw VehicleBackupError.invalidDatabase }
    }

    private static func schemaObjects(_ database: DriveSQL) throws -> [String: SchemaObject] {
        var result: [String: SchemaObject] = [:]
        try database.query("""
            SELECT type,name,tbl_name,sql FROM sqlite_schema
            """) { row in
            guard let kind = DriveSQL.string(row, 0), kind == "table" || kind == "index",
                  let name = DriveSQL.string(row, 1), let table = DriveSQL.string(row, 2), result.count < 128
            else { throw VehicleBackupError.invalidDatabase }
            let source = DriveSQL.string(row, 3)
            guard source != nil || (kind == "index" && name.hasPrefix("sqlite_autoindex_")) else {
                throw VehicleBackupError.invalidDatabase
            }
            result[name] = SchemaObject(kind: kind, table: table, ddl: source ?? "")
        }
        return result
    }

    private static func verifyLinks(_ db: DriveSQL, version: Int) throws {
        // Old or edited schemas can lack foreign keys. Verify relationships
        // needed by the app independently of SQLite's declaration.
        var relationships = [
            ("frame", "trip_id", "trip", "id"), ("reading", "frame_id", "frame", "id"),
            ("gap", "trip_id", "trip", "id"), ("event", "trip_id", "trip", "id")
        ]
        if version >= 2 {
            relationships += [
                ("monitoring_event", "trip_id", "trip", "id"), ("diagnostic_receipt", "trip_id", "trip", "id"),
                ("dtc_finding", "last_trip", "trip", "id"), ("dtc_history", "scan", "diagnostic_receipt", "id")
            ]
            try db.query("""
                SELECT 1 FROM maintenance_attachment a LEFT JOIN maintenance_entry e
                    ON e.id=a.record AND e.kind='work' WHERE e.id IS NULL LIMIT 1
                """) { _ in throw VehicleBackupError.invalidDatabase }
        }
        for (child, reference, table, id) in relationships {
            try db.query("""
                SELECT 1 FROM \(child) c LEFT JOIN \(table) p ON p.\(id)=c.\(reference)
                    WHERE c.\(reference) IS NOT NULL AND p.\(id) IS NULL LIMIT 1
                """) { _ in throw VehicleBackupError.invalidDatabase }
        }
    }

    static func leaveWriteAheadLogging(_ db: DriveSQL) throws {
        try db.query("PRAGMA wal_checkpoint(TRUNCATE)") { row in
            guard sqlite3_column_int(row, 0) == 0 else { throw VehicleBackupError.activeSession }
        }
        var journal: String?
        try db.query("PRAGMA journal_mode=DELETE") { row in journal = DriveSQL.string(row, 0) }
        guard journal == "delete" else { throw VehicleBackupError.activeSession }
    }

    static func writePendingPreferences(_ preferences: VehicleBackupPreferences?, to db: DriveSQL) throws {
        if let preferences {
            try db.handlingUserWrite { try TelemetryArchive.saveLocalState(preferences, key: preferenceKey, in: db) }
        } else {
            try db.run("DELETE FROM health_state WHERE key=?", [.text(preferenceKey)])
        }
    }

    /// Runs before App reads its settings. The pending row survives a killed app.
    /// Replaying a validated snapshot is idempotent until preferences reach disk.
    static func applyPendingPreferences(at file: URL, to defaults: UserDefaults) throws {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let db = try DriveSQL(url: file)
        let hasTable = try db.scalar("SELECT 1 FROM sqlite_schema WHERE type='table' AND name='health_state'")
        guard hasTable != nil else { return }
        var encoded: Data?
        try db.query("SELECT payload FROM health_state WHERE key=?", [.text(preferenceKey)]) { row in
            encoded = DriveSQL.data(row, 0)
        }
        guard let encoded else { return }
        let preferences = try JSONDecoder().decode(VehicleBackupPreferences.self, from: encoded)
        try preferences.validate()
        preferences.apply(to: defaults)
        guard defaults.synchronize() else { return }
        try db.handlingUserWrite { try writePendingPreferences(nil, to: db) }
    }

    static func replace(_ original: URL, with staged: URL) throws {
        guard rename(staged.path, original.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        VehicleBackupFile.syncDirectory(original.deletingLastPathComponent())
    }
}
