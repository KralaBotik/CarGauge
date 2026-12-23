import Foundation

extension TelemetryArchive {
    // The writer only opens/migrates the store. A cancellable task takes a
    // consistent WAL snapshot with its own read-only handle, never the actor's.
    func insight<T: Sendable>(_ read: @escaping @Sendable (DriveSQL) throws -> T) async throws -> T {
        try Task.checkCancellation()
        _ = try database()
        let file = url
        let work = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            let reader = try DriveSQL(url: file, readOnly: true)
            return try reader.transaction(readOnly: true) {
                let value = try read(reader)
                try Task.checkCancellation()
                return value
            }
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: { work.cancel() }
    }

    public func operatingReport(period: OperatingPeriod, now: Date = .now,
                                calendar: Calendar = .current) async throws -> OperatingReport {
        try await insight { try OperatingReport.read($0, period: period, now: now, calendar: calendar) }
    }

    public func operatingPrices() async throws -> [OperatingPrice] {
        try await insight { try OperatingReport.prices($0) }
    }

    public func costOfTrip(id: Int64) async throws -> OperatingTotals {
        try await insight { try OperatingReport.trip($0, id: id) }
    }

    public func passportReport(now: Date = .now) async throws -> PassportReport {
        let cache = passportCache
        return try await insight { try PassportReport.read($0, now: now, cache: cache) }
    }
}
