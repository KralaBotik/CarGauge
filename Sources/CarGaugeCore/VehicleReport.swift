import CSQLite
import Foundation

public enum VehicleReportScope: Hashable, Sendable {
    case trip(Int64?), problem(UUID), survey, surveyRecord(UUID), diagnostics, servicing
}

public enum VehicleReportFormat: String, CaseIterable, Sendable {
    case json, csv, txt

    public var title: String {
        switch self {
        case .json: "Отчёт JSON"
        case .csv: "Телеметрия CSV"
        case .txt: "Сводка TXT"
        }
    }
}

public struct ArchivedReading: Codable, Sendable {
    public let trip: Int64
    public let time: Date
    public let elapsedSeconds: Double
    public let parameter: String
    public let unit: String
    public let value: Double?
    public let quality: String
    public let source: String
    public let dataHex: String?
    public let requestedAt: Date?
    public let protocolID: String?
    public let decoderVersion: Int?
}

public struct ArchivedGap: Codable, Sendable {
    public let trip: Int64
    public let start: Date
    public let resume: Date?
    public let reason: String
}

struct ReportSurvey: Encodable {
    struct Exchange: Encodable {
        let command: String
        let start: Date
        let finish: Date
        let durationMilliseconds: Int
        let outcome: DiagnosticExchange.Outcome
        let rawResponse: String?
        let detail: String?
    }

    let id: UUID
    let started: Date
    let finished: Date?
    let state: DiagnosticReport.State
    let adapter: String?
    let adapterIdentification: String?
    let protocolName: String?
    let profileConfirmedByOwner: VehicleProfile?
    let source: String
    let firstObservedCoolantAt: Date?
    let stationaryConfirmed: Bool
    let modules: [DiagnosticReport.Module]
    let codes: [DiagnosticReport.CodeGroup]
    let readiness: [DiagnosticReadiness]
    let freezeCauses: [String]
    let supported: [DiagnosticPage]
    let measurements: [DiagnosticMeasurement]
    let exchanges: [Exchange]

    init(_ report: DiagnosticReport, includePrivate: Bool) {
        id = report.id
        started = report.startedAt
        finished = report.finishedAt
        state = report.state
        adapter = includePrivate ? report.adapterName : nil
        adapterIdentification = includePrivate ? report.adapterIdentification : nil
        protocolName = report.transportProtocol?.rawValue
        profileConfirmedByOwner = report.profileConfirmedByOwner
        source = report.source
        firstObservedCoolantAt = report.firstObservedCoolantAt
        stationaryConfirmed = report.stationaryConfirmedByUser
        modules = report.modules
        codes = report.codes
        readiness = includePrivate ? report.readiness : report.readiness.map { item in
            var redacted = item
            redacted.bytes = []
            return redacted
        }
        freezeCauses = report.freezeCauses
        supported = report.pages
        measurements = includePrivate ? report.measurements : report.measurements.map { item in
            var redacted = item
            redacted.rawBytes = []
            return redacted
        }
        exchanges = report.exchanges.map {
            Exchange(command: $0.command, start: $0.startedAt, finish: $0.finishedAt,
                     durationMilliseconds: $0.elapsedMilliseconds, outcome: $0.outcome,
                     rawResponse: includePrivate ? $0.rawResponse : nil, detail: includePrivate ? $0.detail : nil)
        }
    }
}

extension TelemetryArchive {
    func surveys(limit: Int? = nil, manualOnly: Bool = false) throws -> [DiagnosticReport] {
        var rows: [DiagnosticReport] = []
        let clause = limit == nil ? "" : " LIMIT ?"
        let source = manualOnly ? " WHERE json_extract(CAST(payload AS TEXT), '$.stationaryConfirmedByUser')=1" : ""
        try database().query("SELECT payload FROM diagnostic_receipt" + source + " ORDER BY utc DESC,id DESC" + clause,
                             limit.map { [.integer(Int64($0))] } ?? []) { row in
            if let bytes = DriveSQL.data(row, 0) {
                rows.append(try JSONDecoder().decode(DiagnosticReport.self, from: bytes))
            }
        }
        return rows
    }

    private func withArchivedReadings(trip: Int64, range: ClosedRange<Date>? = nil,
                                      includePrivate: Bool, visit: (ArchivedReading) throws -> Void) throws {
        let rangeFilter = range == nil ? "" : " AND utc BETWEEN ? AND ?"
        let arguments: [DriveSQL.Value] = [.integer(trip)] +
            (range.map { [.time($0.lowerBound), .time($0.upperBound)] } ?? [])
        try database().query("""
            WITH selected AS (
                SELECT id,utc,elapsed,rate,fuel_method FROM frame WHERE trip_id=?\(rangeFilter)
            )
            SELECT MAX(0,f.elapsed+r.offset) AS offset,r.utc,r.signal,r.value,r.quality,r.bytes,NULL AS method,
                   p.requested_utc,p.protocol_id,p.decoder_version
                FROM selected f JOIN reading r ON r.frame_id=f.id
                LEFT JOIN reading_provenance p ON p.frame_id=r.frame_id AND p.signal=r.signal
            UNION ALL
            SELECT elapsed,utc,NULL,rate,NULL,NULL,fuel_method,NULL,NULL,NULL FROM selected
            ORDER BY offset,signal
            """, arguments) { row in
            let elapsed = sqlite3_column_double(row, 0)
            let date = Date(timeIntervalSince1970: sqlite3_column_double(row, 1))
            let value = DriveSQL.number(row, 3)
            if sqlite3_column_type(row, 2) != SQLITE_NULL {
                guard let wire = UInt8(exactly: sqlite3_column_int64(row, 2)),
                      let signal = DriveSignal(rawValue: wire) else { return }
                try visit(ArchivedReading(trip: trip, time: date, elapsedSeconds: elapsed,
                    parameter: signal.command, unit: signal.unit, value: value,
                    quality: DriveSQL.string(row, 4) ?? "unknown",
                    source: signal == .adapterVoltage ? "adapter" : "anonymous_ecu",
                    dataHex: includePrivate ? DriveSQL.string(row, 5) : nil,
                    requestedAt: DriveSQL.number(row, 7).map(Date.init(timeIntervalSince1970:)),
                    protocolID: DriveSQL.string(row, 8), decoderVersion: DriveSQL.number(row, 9).flatMap { Int(exactly: $0) }))
            } else {
                try visit(ArchivedReading(trip: trip, time: date, elapsedSeconds: elapsed,
                    parameter: "fuel-estimate", unit: "л/ч", value: value,
                    quality: value == nil ? "unknown" : "experimental",
                    source: DriveSQL.string(row, 6) ?? "unavailable", dataHex: nil,
                    requestedAt: nil, protocolID: nil, decoderVersion: nil))
            }
        }
    }

    func archivedGaps(trip: Int64) throws -> [ArchivedGap] {
        var gaps: [ArchivedGap] = []
        try database().query("SELECT started_utc,resumed_utc,reason FROM gap WHERE trip_id=? ORDER BY id", [.integer(trip)]) { row in
            gaps.append(ArchivedGap(trip: trip,
                start: Date(timeIntervalSince1970: sqlite3_column_double(row, 0)),
                resume: DriveSQL.number(row, 1).map(Date.init(timeIntervalSince1970:)),
                reason: DriveSQL.string(row, 2) ?? "unknown"))
        }
        return gaps
    }

    private static let telemetryCSVHeader = "trip,time_utc,elapsed_seconds,parameter,unit,value,quality,source,pid_bytes_hex,request_utc,protocol,decoder_version\n"

    private static func telemetryCSVLine(_ row: ArchivedReading, formatter: ISO8601DateFormatter) -> String {
        let fields = [String(row.trip), formatter.string(from: row.time), String(row.elapsedSeconds), row.parameter,
                      row.unit, row.value.map { String($0) } ?? "", row.quality, row.source, row.dataHex ?? "",
                      row.requestedAt.map { formatter.string(from: $0) } ?? "", row.protocolID ?? "",
                      row.decoderVersion.map(String.init) ?? ""]
        return fields.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ",") + "\n"
    }

}

private struct VehicleReportEnvelope: Encodable {
    struct Code: Encodable {
        let observation: DTCFinding
        let description: DTCDescription?
    }

    let schemaVersion = 1
    let referenceProfile = "Hyundai Elantra HD 2011 · G4FC 1.6 · МКПП"
    let vehicleIdentityVerified = false
    let generated = Date.now
    let coordinates = "not_collected"
    let includesPrivateText: Bool
    let scope: String
    let trips: [RecordedTrip]
    let readings: [ArchivedReading]
    let gaps: [ArchivedGap]
    let codes: [Code]
    let dtcHistory: [DTCHistoryEntry]
    let surveys: [ReportSurvey]
    let rules: [MonitoringRule]
    let events: [MonitoringEvent]
    let maintenance: MaintenanceLedger?
    let usage: MaintenanceUsageDetail?
    let timeline: [HistoryMarker]
    let limitations = [
        "Стандартные OBD-ответы анонимны. Неизвестный результат не означает отсутствия ошибок.",
        "Оценка расхода относится к интервалам со свежими данными. Расход до подключения неизвестен.",
        "Сравнение показаний до и после работ не доказывает причинную связь."
    ]
}

extension TelemetryArchive {
    public func vehicleReport(scope: VehicleReportScope, format: VehicleReportFormat,
                              includePrivate: Bool = false) throws -> Data {
        let db = try database()
        return try db.transaction(readOnly: true) {
            try exportVehicle(scope: scope, format: format, includePrivate: includePrivate)
        }
    }

    public func writeVehicleReport(scope: VehicleReportScope, format: VehicleReportFormat,
                                   includePrivate: Bool = false, to url: URL) async throws {
        let reader = try snapshotReader()
        try await reader.writeReportFile(scope: scope, format: format, includePrivate: includePrivate, to: url)
    }

    private func writeReportFile(scope: VehicleReportScope, format: VehicleReportFormat,
                                 includePrivate: Bool, to url: URL) throws {
        try Task.checkCancellation()
        #if os(iOS)
        let protection: Data.WritingOptions = .completeFileProtection
        #else
        let protection: Data.WritingOptions = []
        #endif
        if format != .csv {
            let data = try vehicleReport(scope: scope, format: format, includePrivate: includePrivate)
            try Task.checkCancellation()
            try data.write(to: url, options: [.atomic, protection])
            return
        }
        try Data().write(to: url, options: [.atomic, protection])
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        do {
            let database = try database()
            try database.transaction(readOnly: true) {
                var buffer = Data()
                _ = try exportVehicle(scope: scope, format: format, includePrivate: includePrivate) { bytes in
                    buffer.append(bytes)
                    if buffer.count >= 65_536 {
                        try Task.checkCancellation()
                        try file.write(contentsOf: buffer)
                        buffer.removeAll(keepingCapacity: true)
                    }
                }
                try Task.checkCancellation()
                try file.write(contentsOf: buffer)
            }
            try file.synchronize()
        } catch {
            try? file.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private func exportVehicle(scope: VehicleReportScope, format: VehicleReportFormat, includePrivate: Bool,
                               csvSink: ((Data) throws -> Void)? = nil) throws -> Data {
        var trips: [RecordedTrip] = []
        var events: [MonitoringEvent] = []
        var sourceSurveys: [DiagnosticReport] = []
        var findings: [DTCFinding] = []
        var history: [DTCHistoryEntry] = []
        var readingRange: ClosedRange<Date>?
        var service: MaintenanceLedger?
        var usage: MaintenanceUsageDetail?
        var reportScope: String
        switch scope {
        case .trip(let selected):
            if let selected, let trip = try trip(id: selected) { trips = [trip] }
            else if selected == nil { trips = try recentTrips(limit: 1) }
            guard !trips.isEmpty else { throw DriveSQL.Failure(message: "Выбранная поездка отсутствует или ещё не записана.") }
            if let trip = trips.first, format != .csv {
                events = try tripMonitoringEvents(trip.id)
                sourceSurveys = try tripSurveys(trip.id)
            }
            reportScope = "trip"
        case .problem(let issue):
            events = try monitoringEvents(issue: issue, limit: nil)
            let ids = Set(events.compactMap(\.tripID)).sorted()
            trips = try ids.compactMap { try trip(id: $0) }
            if let first = events.last?.occurredAt, let last = events.first?.occurredAt {
                readingRange = first.addingTimeInterval(-120)...last.addingTimeInterval(120)
            }
            let codes = Set(events.flatMap(\.relatedDTCs))
            findings = try dtcFindings().filter { codes.contains($0.code) }
            history = try dtcHistory().filter { codes.contains($0.code) }
            for id in ids { sourceSurveys += try tripSurveys(id) }
            reportScope = "problem"
        case .survey:
            sourceSurveys = try surveys(limit: 1, manualOnly: true)
            reportScope = "survey"
        case .surveyRecord(let id):
            guard let report = try recordedSurvey(id.uuidString), report.stationaryConfirmedByUser else {
                throw DriveSQL.Failure(message: "Это обследование пока недоступно в локальном журнале.")
            }
            sourceSurveys = [report]
            reportScope = "survey"
        case .diagnostics:
            sourceSurveys = try surveys()
            findings = try dtcFindings()
            history = try dtcHistory()
            events = try monitoringEvents(limit: nil)
            reportScope = "diagnostics"
        case .servicing:
            let ledger = try maintenanceWithoutAttachments()
            service = includePrivate ? ledger : ledger.redactedCopy()
            if let date = ledger.latestOdometer?.date { usage = try maintenanceUsageDetail(after: date) }
            reportScope = "servicing"
        }

        if format == .csv {
            if reportScope == "survey", let survey = sourceSurveys.first {
                let data = Data(survey.csv(includeRaw: includePrivate).utf8)
                if let csvSink { try csvSink(data); return Data() }
                return data
            }
            if scope == .diagnostics || scope == .servicing {
                throw DriveSQL.Failure(message: "CSV телеметрии доступен для поездки, проблемы или обследования.")
            }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var data = Data()
            func append(_ line: String) throws {
                let bytes = Data(line.utf8)
                if let csvSink { try csvSink(bytes) }
                else {
                    guard data.count <= 64 * 1024 * 1024 - bytes.count else {
                        throw DriveSQL.Failure(message: "Телеметрия слишком велика для памяти. Сохраните отчёт в файл.")
                    }
                    data.append(bytes)
                }
            }
            try append(Self.telemetryCSVHeader)
            for trip in trips {
                try withArchivedReadings(trip: trip.id, range: readingRange, includePrivate: includePrivate) {
                    try append(Self.telemetryCSVLine($0, formatter: formatter))
                }
            }
            return data
        }
        var gaps: [ArchivedGap] = []
        for trip in trips { gaps += try archivedGaps(trip: trip.id) }
        if format == .txt {
            let stamp = Date.now.ISO8601Format()
            var lines = [
                "CarGauge · Hyundai Elantra HD 2011 / G4FC", stamp,
                "Обследований \(sourceSurveys.count) · поездок \(trips.count) · разрывов \(gaps.count)",
                "Событий мониторинга \(events.count) · результатов по DTC \(findings.count)"
            ]
            for trip in trips {
                let km = trip.distanceKm.map { String($0) + " км" } ?? "пробег неизвестен"
                let fuel = trip.litres.map { String($0) + " л" } ?? "расход неизвестен"
                lines.append("Поездка \(trip.startedAt.ISO8601Format()) · \(km) · оценка топлива \(fuel)")
            }
            for event in events {
                lines.append("\(event.occurredAt.ISO8601Format()) · \(event.ruleID) v\(event.ruleVersion) · \(event.kind.rawValue) · \(event.severity.title)")
            }
            for finding in findings {
                lines.append("\(finding.code) · \(finding.status.title) · последнее обнаружение \(finding.lastSeen.ISO8601Format())")
            }
            if let service {
                lines.append("Записей обслуживания \(service.records.count) · заправок \(service.fills.count)")
            }
            if let survey = sourceSurveys.first, reportScope == "survey" {
                let groups = survey.codes.flatMap { group in
                    group.replyGroups.map { "\(group.status.title) · \($0.joined(separator: ", "))" }
                }
                lines += groups
                lines.append(contentsOf: survey.exchanges.map { "\($0.command) · \($0.outcome.title)" })
            }
            lines.append("Технические результаты относятся к фактически полученным данным.")
            return Data((lines.joined(separator: "\n") + "\n").utf8)
        }

        var samples: [ArchivedReading] = []
        var timeline: [HistoryMarker] = []
        for trip in trips {
            try withArchivedReadings(trip: trip.id, range: readingRange, includePrivate: includePrivate) { row in
                guard samples.count < 250_000 else {
                    throw DriveSQL.Failure(message: "Для полной выгрузки телеметрии используйте CSV или резервную копию.")
                }
                samples.append(row)
            }
            timeline += try historyMarkers(trip: trip.id, includePrivate: includePrivate)
        }
        let ruleIDs = Set(events.map(\.ruleID))
        let rules = MonitoringProfile.g4fc.rules.filter { scope == .diagnostics || ruleIDs.contains($0.id) }
        let envelope = VehicleReportEnvelope(includesPrivateText: includePrivate, scope: reportScope,
            trips: trips, readings: samples, gaps: gaps,
            codes: findings.map { .init(observation: $0, description: DTCCatalog.lookup($0.code)) }, dtcHistory: history,
            surveys: sourceSurveys.map { ReportSurvey($0, includePrivate: includePrivate) },
            rules: rules, events: events, maintenance: service, usage: usage, timeline: timeline)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(envelope)
    }

    private func tripMonitoringEvents(_ id: Int64) throws -> [MonitoringEvent] {
        var rows: [MonitoringEvent] = []
        try database().query("SELECT payload FROM monitoring_event WHERE trip_id=? ORDER BY utc", [.integer(id)]) { row in
            if let data = DriveSQL.data(row, 0) { rows.append(try JSONDecoder().decode(MonitoringEvent.self, from: data)) }
        }
        return rows
    }

    private func tripSurveys(_ id: Int64) throws -> [DiagnosticReport] {
        var rows: [DiagnosticReport] = []
        try database().query("SELECT payload FROM diagnostic_receipt WHERE trip_id=? ORDER BY utc", [.integer(id)]) { row in
            if let data = DriveSQL.data(row, 0) { rows.append(try JSONDecoder().decode(DiagnosticReport.self, from: data)) }
        }
        return rows
    }
}
