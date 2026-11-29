import CSQLite
import Foundation

/// Opens a single connection on its actor. A frame, its raw samples, coverage,
/// and trip boundary are written in the same transaction.
public actor TelemetryArchive {
    private struct Active {
        let owner: UUID
        let id: Int64
        let origin: Double
        var previous: TripFrame
        var writeGap = false
        var calendarTrusted = true
    }

    private struct PendingEnd {
        let id: Int64
        let lastObservation: Date
        let reason: String
    }

    private let url: URL
    private let readSnapshotOnly: Bool
    private var connection: DriveSQL?
    private var active: Active?
    private var pendingEnd: PendingEnd?
    private var restoreAwaitingRestart = false
    private var stagingInProgress = false
    private var stagedBackup: URL?
    // Reject older session tasks that resume after stop or replacement.
    private var endedOwners: [UUID] = []

    public init(url: URL) {
        self.url = url
        readSnapshotOnly = false
    }

    private init(snapshotOf url: URL) {
        self.url = url
        readSnapshotOnly = true
    }

    func snapshotReader() throws -> TelemetryArchive {
        _ = try database()
        return TelemetryArchive(snapshotOf: url)
    }

    func database() throws -> DriveSQL {
        guard !restoreAwaitingRestart else { throw VehicleBackupError.restartRequired }
        if let connection { return connection }
        if readSnapshotOnly {
            let reader = try DriveSQL(url: url, readOnly: true)
            connection = reader
            return reader
        }
        try VehicleBackupFile.protectedDirectory(url.deletingLastPathComponent())
        let db = try DriveSQL(url: url)
        try db.execute("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;")
        try db.transaction {
            try Self.installSchema(db)
            try db.execute("UPDATE trip SET finish = 'app_interrupted' WHERE finish IS NULL")
            try db.execute("""
                INSERT INTO gap(trip_id, started_utc, reason)
                SELECT id, last_utc, finish FROM trip
                WHERE finish = 'app_interrupted'
                AND NOT EXISTS (SELECT 1 FROM gap WHERE gap.trip_id = trip.id AND reason = 'app_interrupted')
                """)
        }
        try VehicleBackupFile.protectLiveDatabase(at: url)
        connection = db
        return db
    }

    static func installSchema(_ db: DriveSQL) throws {
        let version = try db.scalar("PRAGMA user_version") ?? 0
        guard (0...2).contains(version) else { throw DriveSQL.Failure(message: "Неподдерживаемая версия локальной истории.") }
        if version == 0 { try db.execute(Self.schemaV1) }
        if version < 2 {
            try db.execute(Self.healthSchema)
            try Self.importV1DiagnosticReceipts(db)
            try db.execute("PRAGMA user_version=2")
        }
        try Self.installFuelEvidenceSchema(db)
        try Self.ensureRecoverySchema(db)
        try db.execute("""
            CREATE TABLE IF NOT EXISTS reading_provenance(
              frame_id INTEGER NOT NULL,signal INTEGER NOT NULL,requested_utc REAL NOT NULL,
              protocol_id TEXT,decoder_version INTEGER NOT NULL CHECK(decoder_version>0),
              PRIMARY KEY(frame_id,signal),FOREIGN KEY(frame_id,signal)
                REFERENCES reading(frame_id,signal) ON DELETE CASCADE
            ) WITHOUT ROWID
            """)
        try db.execute("CREATE INDEX IF NOT EXISTS event_fuel_diagnostics ON event(id) WHERE kind='fuel_diagnostic'")
        try db.execute("""
            CREATE TABLE IF NOT EXISTS frame_stop(
              frame_id INTEGER PRIMARY KEY REFERENCES frame(id) ON DELETE CASCADE,
              seconds REAL NOT NULL CHECK(seconds>0))
            """)
        try db.execute("""
            CREATE TABLE IF NOT EXISTS unassigned_reading_provenance(
              owner TEXT NOT NULL,signal INTEGER NOT NULL,tick REAL NOT NULL,requested_utc REAL NOT NULL,
              protocol_id TEXT,decoder_version INTEGER NOT NULL CHECK(decoder_version>0),
              PRIMARY KEY(owner,signal,tick),FOREIGN KEY(owner,signal,tick)
                REFERENCES unassigned_reading(owner,signal,tick) ON DELETE CASCADE
            ) WITHOUT ROWID
            """)
    }

    public func exportVehicleBackup(at destination: URL, preferences: VehicleBackupPreferences) async throws {
        // Ensure the live schema is initialized on its owning actor. The
        // standalone snapshot reads through a separate connection.
        _ = try database()
        let source = url
        let worker = Task.detached(priority: .utility) {
            try Self.writeBackup(from: source, at: destination, preferences: preferences)
        }
        try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    public func stageVehicleBackup(from source: URL) async throws -> StagedVehicleBackup {
        guard !stagingInProgress else { throw VehicleBackupError.activeSession }
        guard stagedBackup == nil else { throw VehicleBackupError.unsafeDestination }
        stagingInProgress = true
        defer { stagingInProgress = false }
        let folder = url.deletingLastPathComponent()
        let worker = Task.detached(priority: .utility) {
            try VehicleBackupFile.protectedDirectory(folder)
            VehicleBackupFile.removeOldStaging(in: folder)
            let staged = try VehicleBackupFile.stage(source: source, into: folder)
            do {
                let archive = TelemetryArchive(url: staged.file)
                try await archive.prepareIncomingBackup(staged.preferences)
                _ = try VehicleBackupDatabase.validate(staged.file, requiresCompleteSchema: true)
                try Task.checkCancellation()
                return staged
            } catch {
                try? FileManager.default.removeItem(at: staged.file)
                throw error
            }
        }
        let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        stagedBackup = result.file
        return result
    }

    private func prepareIncomingBackup(_ preferences: VehicleBackupPreferences?) throws {
        let db = try database()
        try VehicleBackupDatabase.writePendingPreferences(preferences, to: db)
        try VehicleBackupDatabase.leaveWriteAheadLogging(db)
        connection = nil
    }

    public func installVehicleBackup(_ backup: StagedVehicleBackup,
                                     retaining preferences: VehicleBackupPreferences) throws -> URL? {
        guard !restoreAwaitingRestart else { throw VehicleBackupError.restartRequired }
        guard active == nil, pendingEnd == nil else { throw VehicleBackupError.activeSession }
        guard ownsStagedFile(backup) else { throw VehicleBackupError.unsafeDestination }
        try Task.checkCancellation()
        let files = FileManager.default
        let folder = url.deletingLastPathComponent()
        var rollback: URL?
        if files.fileExists(atPath: url.path) {
            // Do not switch files while any connection could re-create an old WAL.
            try VehicleBackupDatabase.leaveWriteAheadLogging(database())
            connection = nil
            let directory = folder.appending(path: "RestorePoints", directoryHint: .isDirectory)
            try VehicleBackupFile.protectedDirectory(directory)
            try VehicleBackupFile.excludeFromSystemBackup(directory)
            let safePoint = directory.appending(path: "CarGauge-before-restore-\(UUID().uuidString).cargauge")
            try Self.writeBackup(from: url, at: safePoint, preferences: preferences)
            VehicleBackupFile.retireOldRestorePoints(in: directory, newest: safePoint)
            rollback = safePoint
        }
        try Task.checkCancellation()
        try VehicleBackupDatabase.replace(url, with: backup.file)
        stagedBackup = nil
        // SwiftUI owns cached stores and defaults. Require a fresh process before
        // resuming writes so old in-memory state cannot overwrite restored data.
        restoreAwaitingRestart = true
        return rollback
    }

    public func discardStagedVehicleBackup(_ backup: StagedVehicleBackup) {
        if ownsStagedFile(backup) {
            try? FileManager.default.removeItem(at: backup.file)
            stagedBackup = nil
        }
    }

    public nonisolated static func restorePendingPreferences(databaseAt file: URL, defaults: UserDefaults) throws {
        try VehicleBackupDatabase.applyPendingPreferences(at: file, to: defaults)
    }

    private func ownsStagedFile(_ backup: StagedVehicleBackup) -> Bool {
        stagedBackup == backup.file
            && backup.file.deletingLastPathComponent().standardizedFileURL == url.deletingLastPathComponent().standardizedFileURL
            && backup.file.lastPathComponent.hasPrefix(".CarGauge-Restore-")
    }

    private nonisolated static func writeBackup(from source: URL, at destination: URL,
                                                preferences: VehicleBackupPreferences) throws {
        let parent = destination.deletingLastPathComponent()
        let temporary = parent.appending(path: ".CarGauge-Snapshot-\(UUID().uuidString)", directoryHint: .isDirectory)
        try VehicleBackupFile.protectedDirectory(temporary)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let snapshot = temporary.appending(path: "Snapshot.sqlite3")
        let db = try DriveSQL(url: source, readOnly: true)
        let pages = try db.scalar("PRAGMA page_count") ?? 0
        let pageSize = try db.scalar("PRAGMA page_size") ?? 0
        let databaseBytes = pages * pageSize
        guard databaseBytes > 0, databaseBytes <= 8 * 1_024 * 1_024 * 1_024 else { throw VehicleBackupError.sizeLimit }
        try VehicleBackupFile.preflightSpace(at: parent, bytes: UInt64(databaseBytes) * 3 + 1_048_576)
        // The input connection can read committed WAL without acquiring the
        // TelemetryArchive writer. SQLite creates a standalone database.
        try db.withBudget(.seconds(120)) {
            try db.run("VACUUM INTO ?", [.text(snapshot.path)])
        }
        let version = try VehicleBackupDatabase.validate(snapshot, requiresCompleteSchema: true)
        try VehicleBackupFile.package(snapshot: snapshot, destination: destination, version: version, preferences: preferences)
    }

    @discardableResult public func record(owner: UUID, frame: TripFrame) throws -> Int64? {
        guard !endedOwners.contains(owner), frame.monotonic.isFinite else { return nil }
        let db = try database()
        try flushPendingEnd(database: db)
        if let active {
            guard active.owner == owner else { throw DriveSQL.Failure(message: "Переход между сеансами записи.") }
            guard frame.monotonic > active.previous.monotonic else { return active.id }
            let elapsed = frame.monotonic - active.previous.monotonic
            let stopped = frame.rpm == 0 && active.previous.rpm == 0 && elapsed <= TripInterval.maximumGap
            let interrupted = active.writeGap || elapsed > TripInterval.maximumGap || frame.rpm == nil
                || active.previous.rpm == nil || (active.previous.rpm == 0 && frame.rpm != 0)
            let delta = interrupted ? nil : TripInterval.between(active.previous, frame)
            let clockChanged = abs(frame.timestamp.timeIntervalSince(active.previous.timestamp) - elapsed) > 2
            let calendarTrusted = active.calendarTrusted && !clockChanged
            do {
                try db.transaction {
                    try Self.saveFrame(frame, id: active.id, elapsed: frame.monotonic - active.origin,
                                       delta: delta, interrupted: interrupted, calendarTrusted: calendarTrusted, database: db)
                    if stopped, !interrupted {
                        try db.run("INSERT INTO frame_stop(frame_id,seconds) VALUES(?,?)",
                                   [.integer(db.lastID), .real(elapsed)])
                    }
                    if clockChanged && active.calendarTrusted {
                        try db.run("INSERT INTO event(trip_id,utc,kind,payload) VALUES (?,?,?,?)",
                                   [.integer(active.id), .time(frame.timestamp), .text("wall_clock_change"), .text("UTC discontinuity")])
                    }
                    if interrupted {
                        try db.run("INSERT INTO gap(trip_id,started_utc,resumed_utc,reason) VALUES (?,?,?,?)",
                                   [.integer(active.id), .time(active.previous.timestamp), .time(frame.timestamp), .text("coverage")])
                    }
                    try db.run("""
                        UPDATE trip SET last_utc=CASE WHEN ? THEN MAX(last_utc,?) ELSE last_utc END,
                            engine_start_utc=CASE WHEN ? THEN COALESCE(engine_start_utc,?) ELSE engine_start_utc END,
                            finish=CASE WHEN ? THEN 'engine_stopped' ELSE finish END WHERE id=?
                        """, [.integer(calendarTrusted ? 1 : 0), .time(frame.timestamp), .integer(calendarTrusted ? 1 : 0),
                              .time(frame.estimatedEngineStart), .integer(stopped ? 1 : 0), .integer(active.id)])
                }
            } catch {
                self.active?.writeGap = true
                throw error
            }
            self.active = stopped ? nil : Active(owner: owner, id: active.id, origin: active.origin, previous: frame,
                                                 calendarTrusted: calendarTrusted)
            return active.id
        } else if let rpm = frame.rpm, rpm.isFinite, rpm > 0 {
            let id = try db.transaction {
                try db.run("INSERT INTO trip(owner,started_utc,last_utc,engine_start_utc,connected_utc) VALUES (?,?,?,?,?)",
                    [.text(owner.uuidString), .time(frame.timestamp), .time(frame.timestamp),
                     .time(frame.estimatedEngineStart), .time(frame.connectedAt)])
                let id = db.lastID
                try Self.saveFrame(frame, id: id, elapsed: 0, delta: nil, interrupted: false, calendarTrusted: true, database: db)
                try db.run("UPDATE gap SET resumed_utc=? WHERE resumed_utc IS NULL AND trip_id != ?",
                           [.time(frame.timestamp), .integer(id)])
                return id
            }
            active = Active(owner: owner, id: id, origin: frame.monotonic, previous: frame)
            return id
        }
        if !frame.readings.isEmpty {
            try db.transaction {
                for sample in frame.readings where sample.monotonic.isFinite {
                    try db.run("""
                        INSERT INTO unassigned_reading(owner,signal,utc,tick,value,quality,bytes) VALUES(?,?,?,?,?,?,?)
                        ON CONFLICT(owner,signal,tick) DO NOTHING
                        """, [.text(owner.uuidString), .integer(Int64(sample.signal.rawValue)), .time(sample.timestamp),
                              .real(sample.monotonic), .optional(sample.value), .text(sample.quality.rawValue),
                              .text(sample.bytes.map { String(format: "%02X", $0) }.joined())])
                    if let requestedAt = sample.requestedAt, requestedAt.timeIntervalSince1970.isFinite {
                        try db.run("""
                            INSERT INTO unassigned_reading_provenance(owner,signal,tick,requested_utc,protocol_id,decoder_version)
                            VALUES(?,?,?,?,?,?) ON CONFLICT(owner,signal,tick) DO NOTHING
                            """, [.text(owner.uuidString), .integer(Int64(sample.signal.rawValue)),
                                  .real(sample.monotonic), .time(requestedAt),
                                  sample.protocolID.map(DriveSQL.Value.text) ?? .null,
                                  .integer(Int64(sample.vehicleObservation.decoderVersion))])
                    }
                }
            }
        }
        return nil
    }

    func currentTripID(owner: UUID?) -> Int64? {
        active.flatMap { $0.owner == owner ? $0.id : nil }
    }

    public func end(owner: UUID, reason: String, mayResume: Bool = false) throws {
        if !mayResume && !endedOwners.contains(owner) {
            endedOwners.append(owner)
            if endedOwners.count > 64 { endedOwners.removeFirst() }
        }
        if let active, active.owner == owner {
            // Cut the integration cursor before I/O. The next recording attempt retries
            // the pending close even if a write lock or a full disk prevented this call.
            let reliableReason = active.writeGap ? "storage_interrupted" : reason
            pendingEnd = PendingEnd(id: active.id, lastObservation: active.previous.timestamp, reason: reliableReason)
            self.active = nil
        }
        if pendingEnd != nil { try flushPendingEnd(database: database()) }
    }

    private func flushPendingEnd(database db: DriveSQL) throws {
        guard let pendingEnd else { return }
        try db.transaction {
            try db.run("UPDATE trip SET finish=? WHERE id=?", [.text(pendingEnd.reason), .integer(pendingEnd.id)])
            if pendingEnd.reason != "engine_stopped" {
                try db.run("INSERT INTO gap(trip_id,started_utc,reason) VALUES (?,?,?)",
                           [.integer(pendingEnd.id), .time(pendingEnd.lastObservation), .text(pendingEnd.reason)])
            }
        }
        self.pendingEnd = nil
    }

    public func addEvent(kind: String, payload: String, timestamp: Date = .now,
                         owner: UUID? = nil, summary: String? = nil) throws {
        let db = try database()
        let trip = active.flatMap { owner == $0.owner ? .integer($0.id) : nil } ?? DriveSQL.Value.null
        try db.transaction {
            let query = "INSERT INTO event(trip_id,utc,kind,payload) VALUES (?,?,?,?)"
            try db.run(query, [trip, .time(timestamp), .text(kind), .text(payload)])
            if let summary { try db.run(query, [trip, .time(timestamp), .text("dtc_summary"), .text(summary)]) }
        }
    }

    public func recentEvents(limit: Int = 20) throws -> [String] {
        var events: [String] = []
        try database().query("SELECT payload FROM event WHERE kind = 'dtc_summary' ORDER BY id DESC LIMIT ?",
                             [.integer(Int64(max(1, min(limit, 100))))]) { row in
            if let text = DriveSQL.string(row, 0) { events.append(text) }
        }
        return events
    }

    public func recentTrips(before id: Int64? = nil, limit: Int = 50) throws -> [RecordedTrip] {
        let count = DriveSQL.Value.integer(Int64(max(1, min(limit, 100))))
        if let id { return try trips(condition: "t.id < ?", bindings: [.integer(id), count]) }
        return try trips(condition: "1", bindings: [count])
    }

    public func trip(id: Int64) throws -> RecordedTrip? {
        try trips(condition: "t.id = ?", bindings: [.integer(id), .integer(1)]).first
    }

    public func detail(tripID: Int64, channels: Set<DriveSignal>) throws -> (trip: RecordedTrip, plot: TripPlot)? {
        // This actor owns the sole connection. Without an await, both reads see the same revision.
        guard let trip = try trip(id: tripID) else { return nil }
        return (trip, try plot(tripID: tripID, channels: channels))
    }

    public func detailForDisplay(tripID: Int64, channels: Set<DriveSignal>) async throws
        -> (trip: RecordedTrip, plot: TripPlot)? {
        let reader = try snapshotReader()
        return try await reader.detail(tripID: tripID, channels: channels)
    }

    private func trips(condition: String, bindings: [DriveSQL.Value]) throws -> [RecordedTrip] {
        let db = try database()
        var trips: [RecordedTrip] = []
        try db.query("""
            SELECT t.id,t.started_utc,t.last_utc,t.finish,t.engine_start_utc,MAX(f.elapsed),
              SUM(f.observed),SUM(f.km),SUM(CASE WHEN f.km IS NOT NULL THEN f.observed ELSE 0 END),
              SUM(f.litres),SUM(COALESCE(f.fuel_covered_seconds,CASE WHEN f.litres IS NOT NULL THEN f.observed ELSE 0 END)),
              100*SUM(f.paired_litres)/NULLIF(SUM(f.paired_km),0),SUM(f.idle),SUM(f.idle_litres),MAX(f.speed),
              t.connected_utc,
              SUM(COALESCE(f.fuel_paired_seconds,CASE WHEN f.paired_litres IS NOT NULL THEN f.observed ELSE 0 END)),
              CASE WHEN COUNT(DISTINCT CASE WHEN f.litres IS NOT NULL THEN COALESCE(f.fuel_method,'legacy-unknown') END)=1
                THEN MIN(CASE WHEN f.litres IS NOT NULL THEN COALESCE(f.fuel_method,'legacy-unknown') END) END,
              SUM(s.seconds)
            FROM (SELECT * FROM trip t WHERE \(condition) ORDER BY id DESC LIMIT ?) t
              JOIN frame f ON f.trip_id=t.id LEFT JOIN frame_stop s ON s.frame_id=f.id
              GROUP BY t.id ORDER BY t.id DESC
            """, bindings) { row in
            trips.append(RecordedTrip(id: sqlite3_column_int64(row, 0),
                startedAt: Date(timeIntervalSince1970: sqlite3_column_double(row, 1)),
                lastObservation: Date(timeIntervalSince1970: sqlite3_column_double(row, 2)),
                finishReason: DriveSQL.string(row, 3), elapsedSeconds: sqlite3_column_double(row, 5),
                estimatedEngineStart: DriveSQL.number(row, 4).map(Date.init(timeIntervalSince1970:)),
                connectedAt: DriveSQL.number(row, 15).map(Date.init(timeIntervalSince1970:)),
                observedEngineSeconds: sqlite3_column_double(row, 6), distanceKm: DriveSQL.number(row, 7),
                distanceSeconds: sqlite3_column_double(row, 8), litres: DriveSQL.number(row, 9),
                fuelSeconds: sqlite3_column_double(row, 10), averageLitresPer100km: DriveSQL.number(row, 11),
                idleSeconds: sqlite3_column_double(row, 12), idleLitres: DriveSQL.number(row, 13),
                peakSpeed: DriveSQL.number(row, 14), pairedFuelSeconds: DriveSQL.number(row, 16),
                fuelMethod: DriveSQL.string(row, 17), confirmedStoppedSeconds: DriveSQL.number(row, 18)))
        }
        return trips
    }

    public func plot(tripID: Int64, channels: Set<DriveSignal>) throws -> TripPlot {
        let db = try database()
        let binding: [DriveSQL.Value] = [.integer(tripID)]
        var series: [DriveSignal: TripPlotReduction] = [:]
        var last: [DriveSignal: (time: Double, segment: Int, epoch: Int)] = [:]
        var chartEpoch = 0
        var fuelSegment = 0
        var lastFuel: Double?
        var lastFuelExpiry: Double?
        var openFrame: Int64?
        return try db.transaction(readOnly: true) {
            let elapsed = try db.scalar("SELECT MAX(elapsed) FROM frame WHERE trip_id=?", binding) ?? 0
            let frameCount = try db.scalar("SELECT COUNT(*) FROM frame WHERE trip_id=?", binding) ?? 0
            let width = frameCount > 1200 && elapsed.isFinite && elapsed > 0 ? elapsed / 240 : nil
            var fuel = TripPlotReduction(bucketWidth: width)
            let requested = channels.sorted { $0.rawValue < $1.rawValue }
            let filters = requested.isEmpty ? "0" : "r.signal IN (" + Array(repeating: "?", count: requested.count).joined(separator: ",") + ")"
            let signals = requested.map { DriveSQL.Value.integer(Int64($0.rawValue)) }
            try db.query("""
                SELECT f.id,f.elapsed,f.rate,r.signal,r.value,r.quality,r.offset,f.discontinuous,f.fuel_valid_for FROM frame f
                  LEFT JOIN reading r ON r.frame_id=f.id AND \(filters)
                  WHERE f.trip_id=? ORDER BY f.elapsed,f.id
                """, signals + binding) { row in
                let id = sqlite3_column_int64(row, 0)
                let time = sqlite3_column_double(row, 1)
                if openFrame != id {
                    openFrame = id
                    if sqlite3_column_int(row, 7) != 0 {
                        chartEpoch += 1
                        lastFuel = nil
                    }
                    if let rate = DriveSQL.number(row, 2) {
                        if (lastFuel.map { time - $0 > TripInterval.maximumGap } ?? true)
                            || (lastFuelExpiry.map { time > $0 } ?? false) { fuelSegment += 1 }
                        fuel.add(.init(id: id, time: time, value: rate, segment: fuelSegment))
                        lastFuel = time
                        lastFuelExpiry = DriveSQL.number(row, 8).map { time + $0 }
                    } else {
                        lastFuel = nil
                        lastFuelExpiry = nil
                    }
                }
                guard let signal = DriveSignal(rawValue: UInt8(clamping: sqlite3_column_int(row, 3))),
                      channels.contains(signal) else { return }
                let sampleTime = max(0, time + sqlite3_column_double(row, 6))
                let previous = last[signal]
                let horizon = max(TripInterval.maximumGap, signal.cadence * 2.5)
                let joins = previous.map { sampleTime - $0.time <= horizon && $0.epoch == chartEpoch } ?? false
                let segment = (previous?.segment ?? 0) + (joins ? 0 : 1)
                guard DriveSQL.string(row, 5) == DriveReading.Quality.received.rawValue,
                      let value = DriveSQL.number(row, 4) else {
                    last[signal] = (-Double.infinity, segment, chartEpoch)
                    return
                }
                last[signal] = (sampleTime, segment, chartEpoch)
                series[signal, default: TripPlotReduction(bucketWidth: width)].add(.init(id: id, time: sampleTime, value: value, segment: segment))
            }
            let gaps = try db.scalar("SELECT COUNT(*) FROM gap WHERE trip_id=?", [.integer(tripID)]) ?? 0
            return TripPlot(seconds: elapsed, series: series.mapValues { $0.points }, fuel: fuel.points, gaps: Int(gaps))
        }
    }

    public func databaseSize() throws -> Int64 {
        _ = try database()
        return ["", "-wal", "-shm"].reduce(0) { sum, suffix in
            let path = url.path + suffix
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            return sum + ((attributes?[.size] as? NSNumber)?.int64Value ?? 0)
        }
    }

    public func calibration() throws -> FuelCalibrationState {
        let db = try database()
        let epoch = try Self.calibrationEpoch(db)
        let filter = """
            FROM fill f JOIN fuel_calibration_audit a ON a.fill_id=f.id
            WHERE f.id>? AND a.decision='accepted' AND a.method=?
            """
        let args: [DriveSQL.Value] = [.integer(epoch), .text(SpeedDensity.modelKey)]
        let factor = try db.scalar("SELECT SUM(f.litres)/NULLIF(SUM(f.base_litres),0) " + filter, args) ?? 1
        guard factor.isFinite, factor > 0 else { throw FuelCalibrationError.invalid }
        let count = try db.scalar("SELECT COUNT(*) " + filter, args) ?? 0
        let legacy = """
            FROM fill f WHERE NOT EXISTS(SELECT 1 FROM fuel_calibration_audit a WHERE a.fill_id=f.id)
               OR EXISTS(SELECT 1 FROM fuel_calibration_audit a
                         WHERE a.fill_id=f.id AND a.decision='accepted' AND a.method!=?)
            """
        let historicalFactor = try db.scalar("SELECT SUM(f.litres)/NULLIF(SUM(f.base_litres),0) " + legacy, [.text(SpeedDensity.modelKey)])
        let historicalCount = Int(try db.scalar("SELECT COUNT(*) " + legacy, [.text(SpeedDensity.modelKey)]) ?? 0)
        var start: (Double, Date)?
        try db.query("SELECT odometer,utc FROM fill_start WHERE id=1") { row in
            start = (sqlite3_column_double(row, 0), Date(timeIntervalSince1970: sqlite3_column_double(row, 1)))
        }
        return FuelCalibrationState(factor: factor, initialOdometer: start?.0, initialDate: start?.1,
                                    matchedFills: Int(count), historicUnvalidatedFactor: historicalFactor,
                                    historicUnvalidatedFills: historicalCount)
    }

    public func resetCalibration(at date: Date = .now) throws -> FuelCalibrationState {
        let db = try database()
        guard active == nil, pendingEnd == nil else { throw FuelCalibrationError.activeEngine }
        try db.transaction {
            let lastID = try db.integer("SELECT COALESCE(MAX(id),0) FROM fill") ?? 0
            try Self.saveLocalState(lastID, key: "fuel-calibration-epoch", in: db)
            try Self.saveLocalState(date.timeIntervalSince1970, key: "fuel-calibration-reset-utc", in: db)
            try db.run("DELETE FROM fill_start WHERE id=1", [])
        }
        return try calibration()
    }

    private static func calibrationEpoch(_ db: DriveSQL) throws -> Int64 {
        var epoch: Int64 = 0
        try db.query("SELECT CAST(CAST(payload AS TEXT) AS INTEGER) FROM health_state WHERE key='fuel-calibration-epoch'") { row in
            epoch = max(0, sqlite3_column_int64(row, 0))
        }
        return epoch
    }

    public func startCalibration(odometer: Double, at date: Date = .now) throws -> FuelCalibrationState {
        guard try calibration().initialOdometer == nil else { throw FuelCalibrationError.alreadyStarted }
        return try restartCalibration(odometer: odometer, at: date)
    }

    public func restartCalibration(odometer: Double, at date: Date = .now) throws -> FuelCalibrationState {
        guard odometer.isFinite, odometer >= 0 else { throw FuelCalibrationError.invalid }
        guard active == nil, pendingEnd == nil else { throw FuelCalibrationError.activeEngine }
        try database().run("""
            INSERT INTO fill_start(id,odometer,utc,trip_cursor)
            VALUES(1,?,?,(SELECT COALESCE(MAX(id),0) FROM trip))
            ON CONFLICT(id) DO UPDATE SET odometer=excluded.odometer,utc=excluded.utc,trip_cursor=excluded.trip_cursor
            """, [.real(odometer), .time(date)])
        return try calibration()
    }

    public func finishCalibration(odometer: Double, litres: Double, at date: Date = .now,
                                  attestsCoverage: Bool) throws -> FuelCalibrationState {
        let db = try database()
        guard active == nil, pendingEnd == nil else { throw FuelCalibrationError.activeEngine }
        guard attestsCoverage else { throw FuelCalibrationError.unobserved }
        let state = try calibration()
        guard let start = state.initialDate, let startKm = state.initialOdometer else { throw FuelCalibrationError.noStart }
        let officialKm = odometer - startKm
        guard officialKm.isFinite, officialKm > 0, odometer.isFinite, litres.isFinite, litres > 0,
              date > start else { throw FuelCalibrationError.invalid }

        let after = try db.integer("SELECT trip_cursor FROM fill_start WHERE id=1") ?? 0
        let through = try db.integer("SELECT COALESCE(MAX(id),0) FROM trip") ?? 0
        let rejected = try db.transaction { () throws -> FuelCalibrationError? in
            if let rejected = try Self.commitCalibration(db, start: start, end: date, officialKm: officialKm, litres: litres,
                                                          afterTrip: after, throughTrip: through) { return rejected }
            try db.run("UPDATE fill_start SET odometer=?,utc=?,trip_cursor=(SELECT MAX(id) FROM trip) WHERE id=1",
                       [.real(odometer), .time(date)])
            return nil
        }
        if let rejected { throw rejected }
        return try calibration()
    }

    public func calibrateFromJournal(startID: UUID, endID: UUID, attestsCoverage: Bool,
                                     allowsOlderInterval: Bool = false) throws -> FuelCalibrationState {
        let db = try database()
        guard active == nil, pendingEnd == nil else { throw FuelCalibrationError.activeEngine }
        guard attestsCoverage else { throw FuelCalibrationError.unobserved }
        let ledger = try maintenanceWithoutAttachments()
        guard let interval = ledger.calibrationIntervals.first(where: { $0.start.id == startID && $0.end.id == endID }),
              let start = interval.start.date.value, let end = interval.end.date.value, end > start else {
            throw FuelCalibrationError.invalid
        }
        let epoch = try Self.calibrationEpoch(db)
        func reject(_ error: FuelCalibrationError, as decision: String) throws -> FuelCalibrationState {
            try db.transaction {
                try Self.appendCalibrationAudit(db, fill: nil, start: start, end: end, method: SpeedDensity.modelKey,
                    decision: decision, coverage: nil, sources: interval.participants, epoch: epoch)
            }
            throw error
        }
        let resetTime = try db.scalar("SELECT CAST(CAST(payload AS TEXT) AS REAL) FROM health_state WHERE key='fuel-calibration-reset-utc'")
        if !allowsOlderInterval, let resetTime, start.timeIntervalSince1970 < resetTime {
            return try reject(.previousEpoch, as: "before_reset_boundary")
        }
        // A trip crossing an owner-supplied tank boundary makes the interval ambiguous.
        let crossing = try db.scalar("""
            SELECT COUNT(*) FROM trip WHERE (started_utc<? AND last_utc>?)
              OR (started_utc<? AND last_utc>?)
            """, [.time(start), .time(start), .time(end), .time(end)]) ?? 0
        guard crossing == 0 else { return try reject(.unobserved, as: "trip_crosses_fill_boundary") }
        let first = try db.integer("SELECT MIN(id) FROM trip WHERE started_utc>=? AND last_utc<=?",
                                  [.time(start), .time(end)])
        let last = try db.integer("SELECT MAX(id) FROM trip WHERE started_utc>=? AND last_utc<=?",
                                 [.time(start), .time(end)])
        guard let first, let last, first >= 1, first <= last else {
            return try reject(.coverage, as: "no_recorded_trips")
        }
        let rejected = try db.transaction {
            try Self.commitCalibration(db, start: start, end: end, officialKm: interval.distanceKm, litres: interval.litres,
                afterTrip: first - 1, throughTrip: last, sources: interval.participants)
        }
        if let rejected { throw rejected }
        return try calibration()
    }

    private static func commitCalibration(_ db: DriveSQL, start: Date, end date: Date, officialKm: Double,
                                          litres: Double, afterTrip: Int64, throughTrip: Int64,
                                          sources: [MaintenanceFill] = []) throws -> FuelCalibrationError? {
        guard officialKm.isFinite, officialKm > 0, litres.isFinite, litres > 0, date > start else {
            throw FuelCalibrationError.invalid
        }
        let epoch = try calibrationEpoch(db)
        func reject(_ error: FuelCalibrationError, as decision: String,
                    coverage: (engine: Double, fuel: Double, km: Double)? = nil) throws -> FuelCalibrationError {
            try appendCalibrationAudit(db, fill: nil, start: start, end: date, method: SpeedDensity.modelKey,
                decision: decision, coverage: coverage, sources: sources, epoch: epoch)
            return error
        }
        let overlapping = try db.scalar("""
            SELECT COUNT(*) FROM fill f JOIN fuel_calibration_audit a ON a.fill_id=f.id
            WHERE f.id>? AND a.decision='accepted' AND f.start_utc<? AND f.end_utc>?
            """, [.integer(epoch), .time(date), .time(start)]) ?? 0
        guard overlapping == 0 else { return try reject(.alreadyCalibrated, as: "overlapping_interval") }
        let invalid = try db.scalar("""
            SELECT COUNT(*) FROM trip t WHERE t.id>? AND t.id<=?
              AND (t.finish IS NULL OR t.finish!='engine_stopped' OR t.engine_start_utc IS NULL
                OR t.engine_start_utc>t.started_utc+2 OR t.engine_start_utc<? OR t.started_utc<? OR t.last_utc>?
                OR EXISTS(SELECT 1 FROM gap g WHERE g.trip_id=t.id)
                OR EXISTS(SELECT 1 FROM event e WHERE e.trip_id=t.id AND kind='wall_clock_change'))
            """, [.integer(afterTrip), .integer(throughTrip), .time(start), .time(start), .time(date)]) ?? 0
        guard invalid == 0 else { return try reject(.unobserved, as: "unobserved_engine_boundary") }

        var coverage = (engine: 0.0, fuel: 0.0, km: 0.0, base: 0.0, unknownStop: 0.0)
        try db.query("""
            SELECT SUM(x.engine)+SUM(x.before_record), SUM(x.fuel_seconds), SUM(x.paired_km), SUM(x.base),
              SUM(x.unknown_stop)
            FROM (
              SELECT SUM(f.observed) AS engine,
                MAX(0,COALESCE(MIN(CASE WHEN f.rpm=0 THEN f.elapsed END),MAX(f.elapsed))-SUM(f.observed)) AS unknown_stop,
                MAX(0,t.started_utc-t.engine_start_utc) AS before_record,
                SUM(CASE WHEN f.fuel_method=? AND f.base_litres IS NOT NULL
                   THEN COALESCE(f.fuel_paired_seconds,0) ELSE 0 END) AS fuel_seconds,
                SUM(CASE WHEN f.fuel_method=? THEN f.paired_km END) AS paired_km,
                SUM(CASE WHEN f.fuel_method=? THEN f.base_litres END) AS base
              FROM trip t JOIN frame f ON f.trip_id=t.id
              WHERE t.id>? AND t.id<=? GROUP BY t.id
            ) x
            """, [.text(SpeedDensity.modelKey), .text(SpeedDensity.modelKey), .text(SpeedDensity.modelKey),
                  .integer(afterTrip), .integer(throughTrip)]) { row in
            coverage = (sqlite3_column_double(row, 0), sqlite3_column_double(row, 1),
                        sqlite3_column_double(row, 2), sqlite3_column_double(row, 3), sqlite3_column_double(row, 4))
        }
        guard coverage.base > 0, coverage.engine > 0, abs(coverage.fuel - coverage.engine) < 0.000_001,
              (0.90...1.10).contains(coverage.km / officialKm), (litres / coverage.base).isFinite else {
            return try reject(.coverage, as: "insufficient_paired_fuel_coverage",
                              coverage: (coverage.engine, coverage.fuel, coverage.km))
        }
        guard coverage.unknownStop < 0.000_001 else {
            return try reject(.unobservedStop, as: "unobserved_engine_stop_transition",
                              coverage: (coverage.engine, coverage.fuel, coverage.km))
        }
        try db.run("INSERT INTO fill(start_utc,end_utc,km,litres,base_litres,engine_seconds,fuel_seconds,paired_km) VALUES(?,?,?,?,?,?,?,?)",
                   [.time(start), .time(date), .real(officialKm), .real(litres), .real(coverage.base),
                    .real(coverage.engine), .real(coverage.fuel), .real(coverage.km)])
        try appendCalibrationAudit(db, fill: db.lastID, start: start, end: date, method: SpeedDensity.modelKey,
                                   decision: "accepted", coverage: (coverage.engine, coverage.fuel, coverage.km),
                                   sources: sources, epoch: epoch)
        return nil
    }

    private static func saveFrame(_ frame: TripFrame, id: Int64, elapsed: Double,
                           delta: TripInterval?, interrupted: Bool, calendarTrusted: Bool, database db: DriveSQL) throws {
        try db.run("""
            INSERT INTO frame(trip_id,utc,elapsed,rpm,speed,rate,calibration,observed,km,base_litres,litres,
                              paired_km,paired_litres,idle,idle_litres,discontinuous,fuel_method,fuel_valid_for,
                              fuel_covered_seconds,fuel_paired_seconds,calendar_trusted)
                              VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """, [.integer(id), .time(frame.timestamp), .real(elapsed), .optional(frame.rpm), .optional(frame.speed),
                  .optional(frame.fuel?.litresPerHour), .optional(frame.fuel?.calibration),
                  .real(delta?.observedSeconds ?? 0), .optional(delta?.distanceKm), .optional(delta?.baseLitres),
                  .optional(delta?.litres), .optional(delta?.pairedKm), .optional(delta?.pairedLitres),
                  .real(delta?.idleSeconds ?? 0), .optional(delta?.idleLitres), .integer(interrupted ? 1 : 0),
                  frame.fuel.map { .text($0.modelKey) } ?? .null,
                  .optional(frame.fuel?.validUntil.map { $0 - frame.monotonic }),
                  .real(delta?.fuelCoveredSeconds ?? 0), .real(delta?.pairedCoveredSeconds ?? 0),
                  .integer(calendarTrusted ? 1 : 0)])
        let frameID = db.lastID
        for reading in frame.readings {
            try db.run("INSERT INTO reading(frame_id,signal,utc,offset,value,quality,bytes) VALUES(?,?,?,?,?,?,?)",
                       [.integer(frameID), .integer(Int64(reading.signal.rawValue)), .time(reading.timestamp),
                        .real(reading.monotonic - frame.monotonic), .optional(reading.value),
                        .text(reading.quality.rawValue), .text(reading.bytes.map { String(format: "%02X", $0) }.joined())])
            if let requested = reading.requestedAt, requested.timeIntervalSince1970.isFinite {
                try db.run("""
                    INSERT INTO reading_provenance(frame_id,signal,requested_utc,protocol_id,decoder_version)
                    VALUES(?,?,?,?,?)
                    """, [.integer(frameID), .integer(Int64(reading.signal.rawValue)), .time(requested),
                          reading.protocolID.map(DriveSQL.Value.text) ?? .null,
                          .integer(Int64(VehicleParameterRegistry.parameter(reading.signal).decoderVersion))])
            }
        }
    }

    static let schemaV1 = """
        CREATE TABLE trip(id INTEGER PRIMARY KEY,owner TEXT NOT NULL,started_utc REAL NOT NULL,
          last_utc REAL NOT NULL,engine_start_utc REAL,connected_utc REAL,finish TEXT);
        CREATE TABLE frame(id INTEGER PRIMARY KEY,trip_id INTEGER NOT NULL REFERENCES trip(id),
          utc REAL NOT NULL,elapsed REAL NOT NULL,rpm REAL,speed REAL,rate REAL,calibration REAL,observed REAL NOT NULL,
          km REAL,base_litres REAL,litres REAL,paired_km REAL,paired_litres REAL,idle REAL NOT NULL,idle_litres REAL,
          discontinuous INTEGER NOT NULL,fuel_method TEXT,fuel_valid_for REAL,UNIQUE(trip_id,elapsed));
        CREATE TABLE reading(frame_id INTEGER NOT NULL REFERENCES frame(id),signal INTEGER NOT NULL,utc REAL NOT NULL,
          offset REAL NOT NULL,value REAL,quality TEXT NOT NULL,bytes TEXT NOT NULL,PRIMARY KEY(frame_id,signal)) WITHOUT ROWID;
        CREATE TABLE gap(id INTEGER PRIMARY KEY,trip_id INTEGER NOT NULL REFERENCES trip(id),started_utc REAL NOT NULL,
          resumed_utc REAL,reason TEXT NOT NULL);
        CREATE INDEX gap_by_trip ON gap(trip_id);
        CREATE TABLE event(id INTEGER PRIMARY KEY,trip_id INTEGER REFERENCES trip(id),utc REAL NOT NULL,
          kind TEXT NOT NULL,payload TEXT NOT NULL);
        CREATE INDEX event_by_trip ON event(trip_id,kind);
        CREATE TABLE fill(id INTEGER PRIMARY KEY,start_utc REAL NOT NULL,end_utc REAL NOT NULL,km REAL NOT NULL,
          litres REAL NOT NULL,base_litres REAL NOT NULL,engine_seconds REAL NOT NULL,
          fuel_seconds REAL NOT NULL,paired_km REAL NOT NULL);
        CREATE TABLE fill_start(id INTEGER PRIMARY KEY CHECK(id=1),odometer REAL NOT NULL,utc REAL NOT NULL,
          trip_cursor INTEGER NOT NULL);
        PRAGMA user_version=1;
        """
}
