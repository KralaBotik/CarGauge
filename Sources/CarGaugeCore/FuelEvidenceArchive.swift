import CSQLite
import Foundation

extension TelemetryArchive {
    static func installFuelEvidenceSchema(_ db: DriveSQL) throws {
        var columns = Set<String>()
        try db.query("PRAGMA table_info(frame)") { row in
            if let column = DriveSQL.string(row, 1) { columns.insert(column) }
        }
        for (name, type) in [("fuel_covered_seconds", "REAL"), ("fuel_paired_seconds", "REAL"),
                             ("calendar_trusted", "INTEGER")] where !columns.contains(name) {
            try db.execute("ALTER TABLE frame ADD COLUMN \(name) \(type)")
        }
        try db.execute("""
            CREATE TABLE IF NOT EXISTS unassigned_reading(
              id INTEGER PRIMARY KEY, owner TEXT NOT NULL, signal INTEGER NOT NULL, utc REAL NOT NULL,
              tick REAL NOT NULL, value REAL, quality TEXT NOT NULL, bytes TEXT NOT NULL,
              UNIQUE(owner,signal,tick));
            CREATE INDEX IF NOT EXISTS unassigned_reading_latest ON unassigned_reading(signal,id);
            CREATE TABLE IF NOT EXISTS fuel_calibration_audit(
              id INTEGER PRIMARY KEY,
              fill_id INTEGER UNIQUE REFERENCES fill(id),
              start_utc REAL NOT NULL, end_utc REAL NOT NULL, decision_utc REAL NOT NULL,
              method TEXT NOT NULL, reset_epoch INTEGER NOT NULL,
              observed_seconds REAL, fuel_seconds REAL, paired_km REAL,
              uncertainty TEXT NOT NULL, decision TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS fuel_calibration_source(
              audit_id INTEGER NOT NULL REFERENCES fuel_calibration_audit(id),
              purchase TEXT NOT NULL, revision INTEGER NOT NULL, PRIMARY KEY(audit_id,purchase)) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS fuel_calibration_by_purchase ON fuel_calibration_source(purchase);
            """)
    }

    static func invalidateCalibrationForPurchase(_ db: DriveSQL, id: UUID, date: Date?, reason: String) throws {
        try db.run("""
            UPDATE fuel_calibration_audit SET decision=? WHERE decision='accepted' AND (
              id IN (SELECT audit_id FROM fuel_calibration_source WHERE purchase=?)
              OR (? BETWEEN start_utc AND end_utc) OR ? IS NULL
            )
            """, [.text(reason), .text(id.uuidString), .time(date), .time(date)])
    }

    static func appendCalibrationAudit(_ db: DriveSQL, fill: Int64?, start: Date, end: Date,
                                       method: String, decision: String,
                                       coverage: (engine: Double, fuel: Double, km: Double)?,
                                       sources: [MaintenanceFill], epoch: Int64) throws {
        try db.run("""
            INSERT INTO fuel_calibration_audit(fill_id,start_utc,end_utc,decision_utc,method,reset_epoch,
                                               observed_seconds,fuel_seconds,paired_km,uncertainty,decision)
            VALUES (?,?,?,?,?,?,?,?,?,?,?)
            """, [fill.map(DriveSQL.Value.integer) ?? .null, .time(start), .time(end), .time(.now),
                  .text(method), .integer(epoch), .optional(coverage?.engine), .optional(coverage?.fuel),
                  .optional(coverage?.km), .text("model_and_fill_uncertainty_unquantified"), .text(decision)])
        let id = db.lastID
        for source in sources {
            try db.run("INSERT INTO fuel_calibration_source(audit_id,purchase,revision) VALUES(?,?,?)",
                       [.integer(id), .text(source.id.uuidString), .integer(Int64(source.revision ?? 0))])
        }
    }
}
