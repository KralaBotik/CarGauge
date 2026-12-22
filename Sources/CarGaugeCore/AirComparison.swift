import Foundation

/// A snapshot for one trip. Each source keeps its own observation time. No
/// interpolation, timestamp alignment by nearest value, or location coordinates.
public struct AirComparison: Encodable, Sendable {
    public enum Channel: String, Encodable, Sendable {
        case ambient = "0146", intake = "010F", weather = "Open-Meteo"
    }
    public struct Point: Encodable, Sendable {
        public let channel: Channel
        public let timestamp: Date
        public let celsius: Double?
        public let quality: String
        public let payloadHex: String?
        public let city: String?
        public let weatherSource: String?
    }
    public let schema = "CarGauge.air.v1"
    public let weatherCredit = "Open-Meteo https://open-meteo.com/ CC BY 4.0"
    public let tripID: Int64
    public let points: [Point]

    public func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try encoder.encode(self)
    }
}

extension TelemetryArchive {
    public func airComparison(trip: Int64) throws -> AirComparison {
        let db = try database()
        var points = [AirComparison.Point]()
        // Historical 010F/0146 come from the original replies, even if a different
        // source was selected for display. A cached forecast is a single point.
        try db.query("""
            SELECT r.utc,r.signal,r.value,r.quality,r.bytes,NULL,NULL,
                CASE WHEN r.signal=70 THEN EXISTS(
                    SELECT 1 FROM outside_sample s WHERE s.trip_id=f.trip_id AND s.utc=r.utc
                        AND s.source='obd' AND s.degrees=r.value) ELSE 0 END
            FROM frame f JOIN reading r ON r.frame_id=f.id
            WHERE f.trip_id=?1 AND r.signal IN (15,70)
            UNION ALL
            SELECT utc,0,degrees,'model',NULL,city,source,0 FROM (
                SELECT utc,degrees,city,source FROM outside_sample WHERE trip_id=?1 AND source!='obd'
                UNION
                SELECT utc,degrees,city,source FROM air_reference WHERE trip_id=?1 AND source!='obd'
            )
            ORDER BY 1,2
            """, [.integer(trip)]) { row in
            guard let time = DriveSQL.number(row, 0), let raw = DriveSQL.number(row, 1),
                  let quality = DriveSQL.string(row, 3) else { return }
            let channel: AirComparison.Channel = raw == 70 ? .ambient : (raw == 15 ? .intake : .weather)
            let accepted = quality == "received"
            let status = channel == .ambient && accepted
                ? (DriveSQL.number(row, 7) == 1 ? "ownerChecked" : "unverifiedECU") : quality
            let city = DriveSQL.string(row, 5)
            points.append(.init(channel: channel, timestamp: Date(timeIntervalSince1970: time),
                                celsius: accepted || channel == .weather ? DriveSQL.number(row, 2) : nil,
                                quality: status, payloadHex: accepted ? DriveSQL.string(row, 4) : nil,
                                city: city == "" ? nil : city, weatherSource: DriveSQL.string(row, 6)))
        }
        return AirComparison(tripID: trip, points: points)
    }
}
