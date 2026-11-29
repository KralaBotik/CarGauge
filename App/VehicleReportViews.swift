import CarGaugeCore
import SwiftUI

@MainActor
struct VehicleReportSheet: View {
    let archive: TelemetryArchive
    let initialScope: VehicleReportScope
    @Environment(\.dismiss) private var dismiss
    @Environment(\.gaugePalette) private var palette
    @State private var scope: VehicleReportScope?
    @State private var includePrivate = false
    @State private var prepared: TemporaryExportStore.Lease?
    @State private var presenting: TemporaryExportStore.Lease?
    @State private var request: ReportRequest?
    @State private var message: String?

    private struct ReportRequest: Identifiable {
        enum Kind {
            case vehicle(VehicleReportScope, VehicleReportFormat, Bool)
            case fuel
        }
        let id = UUID()
        let kind: Kind

        var filename: String {
            switch kind {
            case .vehicle(_, let format, _): "CarGauge.\(format.rawValue)"
            case .fuel: "CarGauge-fuel-diagnostics.json"
            }
        }
    }

    var body: some View {
        GaugePage(spacing: GaugeSpacing.section) {
            Button("Закрыть") { dismiss() }.buttonStyle(GaugeActionStyle())
            GaugeHeading(title: "Поделиться отчётом", subtitle: "Файл формируется на iPhone.")
                .accessibilityIdentifier("report-export-screen")
            GaugeSection(title: "Отчёт") {
                Picker("Данные", selection: $scope) {
                    Text(label(initialScope)).tag(nil as VehicleReportScope?)
                    ForEach(otherScopes, id: \.self) { item in Text(label(item)).tag(Optional(item)) }
                }
                .pickerStyle(.menu)
                Toggle("Добавить личные заметки и исходные ответы", isOn: $includePrivate)
                Text("По умолчанию скрыты пользовательские названия и заметки. В отчёт входят значения и даты. Фото и чеки доступны в резервной копии.")
                    .font(.footnote).foregroundStyle(palette.muted)
                ForEach(formats, id: \.self) { format in
                    Button(format.title) { start(.vehicle(scope ?? initialScope, format, includePrivate)) }
                        .buttonStyle(GaugeActionStyle())
                        .disabled(request != nil)
                        .accessibilityIdentifier("prepare-report-\(format.rawValue)")
                }
                if (scope ?? initialScope) == .diagnostics {
                    Button("Журнал расчёта расхода") { start(.fuel) }
                        .buttonStyle(GaugeActionStyle())
                        .disabled(request != nil)
                        .accessibilityIdentifier("prepare-fuel-journal")
                }
                if let prepared {
                    Button { Task { await share(prepared) } } label: {
                        Label("Поделиться файлом", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(GaugeActionStyle())
                    .accessibilityIdentifier("share-report-file")
                }
                if request != nil { ProgressView("Подготовка файла") }
                if let message { Text(message).font(.footnote).foregroundStyle(palette.warning) }
            }
            GaugeSection(title: "Резервная копия") {
                Text("Создание и восстановление полной копии доступны в настройках. Она содержит частные записи, фотографии, имена файлов и исходные метаданные вложений.")
                    .font(.footnote).foregroundStyle(palette.muted)
            }
        }
        .onChange(of: scope) { _, _ in reset() }
        .onChange(of: includePrivate) { _, _ in reset() }
        .onDisappear { if presenting == nil { reset() } }
        .task(id: request?.id) {
            if let request { await prepare(request) }
        }
        .task(id: prepared?.id) {
            guard let prepared else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, prepared.expiresAt.timeIntervalSinceNow)))
                if presenting == nil, self.prepared?.id == prepared.id {
                    releasePrepared()
                    message = "Срок временного файла истёк. Подготовьте отчёт ещё раз."
                }
            } catch { /* A replacement report owns a different copy. */ }
        }
        .sheet(item: $presenting, onDismiss: releasePrepared) { lease in
            ExportShareController(url: lease.url, complete: { presenting = nil })
        }
    }

    private var formats: [VehicleReportFormat] {
        (scope ?? initialScope) == .servicing || (scope ?? initialScope) == .diagnostics ? [.json, .txt] : [.json, .csv, .txt]
    }

    private var otherScopes: [VehicleReportScope] {
        let common: [VehicleReportScope] = [.trip(nil), .survey, .diagnostics, .servicing]
        return common.filter { $0 != initialScope }
    }

    private func label(_ scope: VehicleReportScope) -> String {
        switch scope {
        case .trip(let id): id == nil ? "Последняя поездка" : "Выбранная поездка"
        case .problem: "Выбранная проблема"
        case .survey: "Последнее сохранённое обследование"
        case .surveyRecord: "Выбранное обследование"
        case .diagnostics: "Диагностическая история"
        case .servicing: "Обслуживание"
        }
    }

    private func start(_ kind: ReportRequest.Kind) {
        reset()
        request = ReportRequest(kind: kind)
    }

    private func reset() {
        request = nil
        message = nil
        releasePrepared()
    }

    private func releasePrepared() {
        guard let prepared else { return }
        self.prepared = nil
        Task { await TemporaryExportStore.shared.release(prepared) }
    }

    private func prepare(_ job: ReportRequest) async {
        let store = TemporaryExportStore.shared
        var lease: TemporaryExportStore.Lease?
        do {
            let file = try await store.reserve(filename: job.filename)
            lease = file
            switch job.kind {
            case .vehicle(let scope, let format, let includePrivate):
                try await archive.writeVehicleReport(scope: scope, format: format, includePrivate: includePrivate, to: file.url)
                try await store.protect(file)
            case .fuel:
                let data = try await archive.fuelDiagnosticReport()
                try await store.write(data, to: file)
            }
            try Task.checkCancellation()
            guard request?.id == job.id else {
                await store.release(file)
                return
            }
            prepared = file
            request = nil
        } catch {
            if let lease { await store.release(lease) }
            if request?.id == job.id {
                request = nil
                if !(error is CancellationError) { message = error.localizedDescription }
            }
        }
    }

    private func share(_ lease: TemporaryExportStore.Lease) async {
        let store = TemporaryExportStore.shared
        let exists = await store.beginSharing(lease)
        guard prepared?.id == lease.id else {
            await store.release(lease)
            return
        }
        if exists { presenting = lease }
        else {
            releasePrepared()
            message = "Временный файл недоступен. Подготовьте отчёт ещё раз."
        }
    }
}

struct ServicingComparisonRequest: Identifiable {
    let record: MaintenanceRecord
    let component: MaintenanceComponent
    var id: UUID { record.id }
}

struct ServicingComparisonSheet: View {
    let drive: DriveMonitor
    let request: ServicingComparisonRequest
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [VehicleComparison] = []
    @State private var selected: RecordedTrip?
    @State private var error: String?

    var body: some View {
        GaugePage(spacing: GaugeSpacing.section) {
            Button("Закрыть") { dismiss() }.buttonStyle(GaugeActionStyle())
            GaugeHeading(title: "До и после обслуживания", subtitle: request.component.title)
                .accessibilityIdentifier("service-comparison")
            Text("Сравнение использует записанные поездки рядом с работой. Требуются прогретый холостой ход и сопоставимые температура воздуха и нагрузка.")
            if rows.isEmpty {
                Text(error ?? "Сопоставимых данных пока недостаточно.").font(.subheadline)
            }
            ForEach(rows) { result in
                GaugeSection(title: result.signal.title) {
                    Text(result.context).font(.footnote)
                    LabeledContent("До · \(result.beforeTrips) поездки", value: amount(result.before, unit: result.signal.unit))
                    LabeledContent("После · \(result.afterTrips) поездки", value: amount(result.after, unit: result.signal.unit))
                    if let before = result.beforeTripID {
                        Button("График до работы") { Task { selected = try? await drive.archive.trip(id: before) } }.buttonStyle(GaugeActionStyle())
                    }
                    if let after = result.afterTripID {
                        Button("График после работы") { Task { selected = try? await drive.archive.trip(id: after) } }.buttonStyle(GaugeActionStyle())
                    }
                }
            }
            Text("Изменение наблюдений само по себе не доказывает влияние ремонта.").font(.footnote)
        }
        .task {
            guard let date = request.record.date.value, request.record.date.certainty == .exact else { return }
            do { rows = try await drive.archive.compareServicing(at: date, signals: request.component.comparableSignals) }
            catch { self.error = error.localizedDescription }
        }
        .sheet(item: $selected) { DriveTripDetail(drive: drive, trip: $0) }
    }
}

struct FuelComparisonSheet: View {
    let drive: DriveMonitor
    @Environment(\.dismiss) private var dismiss
    @State private var result: FuelTripComparison?
    @State private var error: String?

    var body: some View {
        GaugePage(spacing: GaugeSpacing.section) {
            Button("Закрыть") { dismiss() }.buttonStyle(GaugeActionStyle())
            GaugeHeading(title: "Расход по сопоставимым поездкам",
                         subtitle: "Одинаковая калибровка, близкие скорость, температура воздуха и доля холостого хода.")
            if let result {
                GaugeSection(title: "Две наблюдавшиеся поездки") {
                    LabeledContent(result.older.startedAt.formatted(date: .abbreviated, time: .shortened),
                                   value: amount(result.older.averageLitresPer100km, unit: "л/100 км"))
                    LabeledContent(result.newer.startedAt.formatted(date: .abbreviated, time: .shortened),
                                   value: amount(result.newer.averageLitresPer100km, unit: "л/100 км"))
                    LabeledContent("Разница средней скорости", value: amount(result.meanSpeedDifference, unit: "км/ч"))
                }
            } else { Text(error ?? "Сопоставимые поездки с достаточным покрытием пока не найдены.") }
            Text("Оценка расхода остаётся экспериментальной. Сравнение используется как наблюдение.").font(.footnote)
        }
        .task {
            do { result = try await drive.archive.comparableFuelTrips() }
            catch { self.error = error.localizedDescription }
        }
    }
}

private func amount(_ value: Double?, unit: String) -> String {
    value.map { $0.formatted(.number.precision(.fractionLength(0...2))) + " " + unit } ?? "—"
}
