import CSQLite
import Foundation

public struct LastVehicleReading: Sendable {
    public let signal: DriveSignal
    public let value: Double
    public let date: Date
}

extension TelemetryArchive {
    public func lastReceived(_ signal: DriveSignal) throws -> LastVehicleReading? {
        var result: LastVehicleReading?
        try database().query("""
            SELECT r.utc, r.value FROM reading r JOIN frame f ON f.id=r.frame_id
            WHERE r.signal=? AND r.quality='received' AND r.value IS NOT NULL
            ORDER BY f.id DESC LIMIT 1
            """, [.integer(Int64(signal.rawValue))]) { row in
            guard let value = DriveSQL.number(row, 1), value.isFinite else { return }
            result = LastVehicleReading(signal: signal, value: value,
                                        date: Date(timeIntervalSince1970: sqlite3_column_double(row, 0)))
        }
        return result
    }
}
