import CSQLite
import Foundation

public enum FuelRejection: String, Codable, Sendable {
    case profileUnconfirmed, inputsUnavailable, engineStopped, fuelMode, nonStoichiometric
    case invalidValue, loadSamplesSeparated, fuelInputsTransition, replyTimeout, linkLost
}

public struct FuelInputAge: Codable, Equatable, Sendable {
    public let signal: DriveSignal
    public let pid: String
    public let ageSeconds: Double?
    public let freshnessLimit: Double
    public let quality: DriveReading.Quality?
    public let fresh: Bool
}

public struct FuelEvaluation: Sendable {
    public let rate: FuelRate?
    public let coherentSpeed: DriveReading?
    public let reason: FuelRejection?
    public let affectedSignals: [DriveSignal]
    public let inputAges: [FuelInputAge]
    public let fuelStatusBytes: [UInt8]?
    public let mapRPMSeparation: Double?

    /// A cached observation expired; no newer contradictory response was received.
    public var allowsPriorFuelWindow: Bool {
        reason == .inputsUnavailable && !affectedSignals.isEmpty && affectedSignals.allSatisfy { signal in
            inputAges.contains { $0.signal == signal && $0.quality == .received && !$0.fresh
                && ($0.ageSeconds ?? 0) > $0.freshnessLimit }
        }
    }
}

public struct FuelDiagnostic: Codable, Equatable, Sendable {
    public let date: Date
    public let reason: FuelRejection?
    public let affectedPIDs: [String]
    public let inputs: [FuelInputAge]
    public let fuelStatusBytes: [UInt8]?
    public let mapRPMSeparation: Double?
    public let lastSuccess: Date?
    public let background: Bool
    public let command: String?
}

public struct FuelDiagnosticJournal: Sendable {
    private var recent: FuelDiagnostic?
    private var lastSuccess: Date?
    private var lastWrittenMonotonic: Double?
    public init() {}

    public mutating func observe(_ evaluation: FuelEvaluation, at timestamp: Date, monotonic: Double,
                                 background: Bool, command: String? = nil) -> FuelDiagnostic? {
        if evaluation.rate != nil { lastSuccess = timestamp }
        let ids = evaluation.affectedSignals.map(\.command)
        let changed = recent == nil || recent?.reason != evaluation.reason || recent?.affectedPIDs != ids
            || recent?.fuelStatusBytes != evaluation.fuelStatusBytes || recent?.command != command
        let reminder = evaluation.reason != nil && lastWrittenMonotonic.map { monotonic - $0 >= 15 } == true
        guard changed || reminder else { return nil }
        let entry = FuelDiagnostic(date: timestamp, reason: evaluation.reason, affectedPIDs: ids,
            inputs: evaluation.inputAges, fuelStatusBytes: evaluation.fuelStatusBytes, mapRPMSeparation: evaluation.mapRPMSeparation,
            lastSuccess: lastSuccess, background: background, command: command)
        recent = entry
        lastWrittenMonotonic = monotonic
        return entry
    }
}

extension TelemetryArchive {
    public func saveFuelDiagnostic(_ entry: FuelDiagnostic, owner: UUID) throws {
        let db = try database()
        let tripID = currentTripID(owner: owner)
        let payload = String(decoding: try JSONEncoder().encode(entry), as: UTF8.self)
        try db.transaction {
            try db.run("INSERT INTO event(trip_id,utc,kind,payload) VALUES(?,?,'fuel_diagnostic',?)",
                       [tripID.map(DriveSQL.Value.integer) ?? .null, .time(entry.date), .text(payload)])
            try db.run("""
                DELETE FROM event WHERE kind='fuel_diagnostic' AND id <
                  (SELECT id FROM event WHERE kind='fuel_diagnostic' ORDER BY id DESC LIMIT 1 OFFSET 799)
                """, [])
        }
    }

    public func fuelDiagnosticReport() throws -> Data {
        struct Report: Encodable {
            let schemaVersion = 1
            let estimator = FuelRate.method
            let entries: [FuelDiagnostic]
        }
        var rows: [FuelDiagnostic] = []
        try database().query("SELECT payload FROM event WHERE kind='fuel_diagnostic' ORDER BY id LIMIT 800") { row in
            if let text = DriveSQL.string(row, 0) {
                rows.append(try JSONDecoder().decode(FuelDiagnostic.self, from: Data(text.utf8)))
            }
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Report(entries: rows))
    }
}
