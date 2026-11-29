import CSQLite
import Foundation

public struct ArchiveRecoveryIssue: Codable, Sendable, Identifiable {
    public let kind: String
    public let reference: String
    public var id: String { kind + ":" + reference }
}

extension TelemetryArchive {
    static func ensureRecoverySchema(_ db: DriveSQL) throws {
        try db.execute("""
            CREATE TABLE IF NOT EXISTS archive_recovery_issue(
                kind TEXT NOT NULL, reference TEXT NOT NULL, PRIMARY KEY(kind,reference)
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS archive_attachment_quarantine(
                record TEXT NOT NULL,id TEXT NOT NULL,name TEXT NOT NULL,
                media_type TEXT NOT NULL,bytes BLOB NOT NULL,PRIMARY KEY(record,id)
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS archive_diagnostic_quarantine (
                reference TEXT PRIMARY KEY, bytes BLOB NOT NULL
            ) WITHOUT ROWID;
            """)
        if try db.scalar("SELECT COUNT(*) FROM pragma_foreign_key_list('maintenance_attachment')") == 0 {
            try db.execute("""
                INSERT OR IGNORE INTO archive_attachment_quarantine
                SELECT a.* FROM maintenance_attachment a
                LEFT JOIN maintenance_entry e ON e.kind='work' AND e.id=a.record
                WHERE e.id IS NULL;
                INSERT OR IGNORE INTO archive_recovery_issue
                SELECT 'orphan_attachment', record || '/' || id FROM archive_attachment_quarantine;
                CREATE TABLE maintenance_attachment_v2(
                  record TEXT NOT NULL,id TEXT NOT NULL,name TEXT NOT NULL,media_type TEXT NOT NULL,bytes BLOB NOT NULL,
                  record_kind TEXT NOT NULL DEFAULT 'work' CHECK(record_kind='work'), PRIMARY KEY(record,id),
                  FOREIGN KEY(record_kind,record) REFERENCES maintenance_entry(kind,id) ON DELETE CASCADE
                ) WITHOUT ROWID;
                INSERT INTO maintenance_attachment_v2(record,id,name,media_type,bytes)
                SELECT a.record,a.id,a.name,a.media_type,a.bytes FROM maintenance_attachment a
                JOIN maintenance_entry e ON e.kind='work' AND e.id=a.record;
                DROP TABLE maintenance_attachment;
                ALTER TABLE maintenance_attachment_v2 RENAME TO maintenance_attachment;
                """)
        }
        guard try db.scalar("SELECT 1 FROM health_state WHERE key='legacy-event-recovery-audit-v1'") == nil else { return }
        struct Envelope: Decodable { let survey: DiagnosticReport }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        // Old releases left undecodable envelopes in event. Keep every byte and
        // surface a reference so an exported backup can be examined later.
        try db.query("""
            SELECT id,CASE WHEN length(payload) <= 524288 THEN payload END
            FROM event WHERE kind IN ('automatic_dtc','manual_survey') ORDER BY id
            """) { row in
            let identifier = sqlite3_column_int64(row, 0)
            let report = DriveSQL.string(row, 1).flatMap { try? decoder.decode(Envelope.self, from: Data($0.utf8)) }
            if report == nil {
                try db.run("INSERT OR IGNORE INTO archive_recovery_issue(kind,reference) VALUES(?,?)",
                           [.text("legacy_diagnostic_json"), .text(String(identifier))])
            }
        }
        try saveLocalState(true, key: "legacy-event-recovery-audit-v1", in: db)
    }

    public func recoveryIssues() throws -> [ArchiveRecoveryIssue] {
        var issues: [ArchiveRecoveryIssue] = []
        try database().query("SELECT kind,reference FROM archive_recovery_issue ORDER BY kind,reference") { row in
            if let kind = DriveSQL.string(row, 0), let reference = DriveSQL.string(row, 1) {
                issues.append(.init(kind: kind, reference: reference))
            }
        }
        return issues
    }

    func quarantineDiagnostic(name: String, bytes: Data?) throws {
        let db = try database()
        let digest = bytes.map { BackupDigest.bytes($0).map { String(format: "%02x", $0) }.joined() }
        let reference = digest.map { name + "/" + $0 } ?? name
        try db.handlingUserWrite {
            if let bytes {
                try db.run("INSERT OR IGNORE INTO archive_diagnostic_quarantine(reference,bytes) VALUES(?,?)",
                           [.text(reference), .blob(bytes)])
            }
            try db.run("INSERT OR IGNORE INTO archive_recovery_issue(kind,reference) VALUES(?,?)",
                       [.text(bytes == nil ? "legacy_diagnostic_external" : "legacy_diagnostic_quarantine"), .text(reference)])
        }
    }

    public func quarantinedDiagnostic(reference: String) throws -> Data? {
        var payload: Data?
        try database().query("""
            SELECT bytes FROM archive_diagnostic_quarantine WHERE reference=? AND length(bytes)<=8388608
            """, [.text(reference)]) { row in payload = DriveSQL.data(row, 0) }
        return payload
    }
}
