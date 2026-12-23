import CSQLite
import Foundation

/// Calendar windows are half-open in the user's time zone. Custom endpoints
/// are both inclusive days. A live period compares to the same part of its predecessor.
public enum OperatingPeriod: Equatable, Sendable {
    case today, week, month, year, all, custom(Date, Date)

    func windows(now: Date, calendar: Calendar, earliest: Date?) throws -> (DateInterval?, DateInterval?) {
        guard now.timeIntervalSince1970.isFinite else { throw OperatingError.period }
        if self == .all {
            guard let earliest, earliest <= now else { return (nil, nil) }
            return (DateInterval(start: calendar.startOfDay(for: earliest), end: now), nil)
        }
        let start: Date
        let end: Date
        let previousStart: Date
        if case .custom(let first, let last) = self {
            let from = calendar.startOfDay(for: first)
            let to = calendar.startOfDay(for: min(last, now))
            guard from <= to, from <= now,
                  let upper = calendar.date(byAdding: .day, value: 1, to: to),
                  let count = calendar.dateComponents([.day], from: from, to: upper).day,
                  let previous = calendar.date(byAdding: .day, value: -count, to: from) else {
                throw OperatingError.period
            }
            start = from
            end = upper
            previousStart = previous
        } else {
            let component: Calendar.Component = switch self {
            case .today: .day
            case .week: .weekOfYear
            case .month: .month
            case .year: .year
            default: throw OperatingError.period
            }
            guard let range = calendar.dateInterval(of: component, for: now),
                  let previous = calendar.date(byAdding: component, value: -1, to: range.start) else {
                throw OperatingError.period
            }
            start = range.start
            end = range.end
            previousStart = previous
        }

        let current = DateInterval(start: start, end: min(end, now))
        // Preserve the local calendar day offset and time of day across DST.
        // In a shorter previous month, stop at the next month boundary.
        let offset = calendar.dateComponents([.day, .hour, .minute, .second, .nanosecond],
                                             from: start, to: current.end)
        guard let projected = calendar.date(byAdding: offset, to: previousStart) else {
            throw OperatingError.period
        }
        let previous = DateInterval(start: previousStart, end: end <= now ? start : min(start, projected))
        return (current, previous)
    }
}

public struct OperatingPrice: Identifiable, Equatable, Sendable {
    public let id: Int64
    public let effective: Date
    public let rubles: Double
}

public struct OperatingBucket: Identifiable, Sendable {
    public let date: Date
    public let totals: OperatingTotals
    public var id: Date { date }
}

public struct OperatingReport: Sendable {
    public let current: OperatingTotals
    public let previous: OperatingTotals?
    public let range: DateInterval?
    public let previousRange: DateInterval?
    public let granularity: Calendar.Component
    public let series: [OperatingBucket]
    public let prices: [OperatingPrice]
    public let unassignedFills: Int

    static let schema = """
        CREATE TABLE IF NOT EXISTS operating_price(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            effective_utc REAL NOT NULL UNIQUE,
            kopecks INTEGER NOT NULL CHECK(kopecks > 0 AND typeof(kopecks)='integer')
        );
        """

    static func prices(_ db: DriveSQL) throws -> [OperatingPrice] {
        var result: [OperatingPrice] = []
        try db.query("SELECT id,effective_utc,kopecks FROM operating_price ORDER BY effective_utc DESC") { row in
            try Task.checkCancellation()
            result.append(OperatingPrice(id: sqlite3_column_int64(row, 0),
                                         effective: Date(timeIntervalSince1970: sqlite3_column_double(row, 1)),
                                         rubles: Double(sqlite3_column_int64(row, 2)) / 100))
        }
        return result
    }
}

enum OperatingError: LocalizedError {
    case period, price, priceConflict, missing
    var errorDescription: String? {
        switch self {
        case .period: "Проверьте даты периода."
        case .price: "Введите положительную цену за литр в рублях и копейках."
        case .priceConflict: "На это время уже задана цена. Исправьте существующую запись."
        case .missing: "Запись уже удалена. Обновите историю цен."
        }
    }
}

extension TelemetryArchive {
    /// Prices are an explicit valuation timeline, independent of calibration and receipts.
    public func setOperatingPrice(rubles: Double, effective: Date, replacing: Int64? = nil) throws {
        let amount = rubles * 100
        guard amount.isFinite, abs(amount - amount.rounded()) < 0.000001,
              let kopecks = Int64(exactly: amount.rounded()), kopecks > 0,
              effective.timeIntervalSince1970.isFinite else { throw OperatingError.price }
        let db = try database()
        try db.transaction {
            let time = DriveSQL.Value.time(effective)
            let conflict = try db.scalar("SELECT 1 FROM operating_price WHERE effective_utc=? AND id IS NOT ?",
                                         [time, replacing.map(DriveSQL.Value.integer) ?? .null])
            guard conflict == nil else { throw OperatingError.priceConflict }
            let values: [DriveSQL.Value] = [time, .integer(kopecks)]
            if let replacing {
                try db.run("UPDATE operating_price SET effective_utc=?,kopecks=? WHERE id=?",
                           values + [.integer(replacing)])
                guard try db.scalar("SELECT changes()") == 1 else { throw OperatingError.missing }
            } else {
                try db.run("INSERT INTO operating_price(effective_utc,kopecks) VALUES(?,?)", values)
            }
        }
    }

    public func removeOperatingPrice(id: Int64) throws {
        let db = try database()
        try db.run("DELETE FROM operating_price WHERE id=?", [.integer(id)])
        guard try db.scalar("SELECT changes()") == 1 else { throw OperatingError.missing }
    }
}
