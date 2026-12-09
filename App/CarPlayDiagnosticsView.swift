import CarGaugeCore
import SwiftUI
import UniformTypeIdentifiers

struct CarPlayDiagnosticsView: View {
    let journal: CarPlayDiagnosticJournal
    let session: UUID
    @Environment(\.dismiss) private var dismiss
    @Environment(\.gaugePalette) private var palette
    @State private var period = Period.hour
    @State private var from = Date.now.addingTimeInterval(-3600)
    @State private var through = Date.now
    @State private var document: CarPlayJournalDocument?
    @State private var exporting = false
    @State private var working = false
    @State private var message: String?
    @State private var error: String?

    private enum Period: CaseIterable, Identifiable {
        case fifteen, thirty, hour, twoHours, day, custom

        var id: Self { self }
        var title: String {
            switch self {
            case .fifteen: "15 минут"
            case .thirty: "30 минут"
            case .hour: "60 минут"
            case .twoHours: "120 минут"
            case .day: "24 часа"
            case .custom: "Выбрать даты"
            }
        }

        var seconds: TimeInterval? {
            switch self {
            case .fifteen: 900
            case .thirty: 1800
            case .hour: 3600
            case .twoHours: 7200
            case .day: 86_400
            case .custom: nil
            }
        }
    }

    var body: some View {
        NavigationStack {
            GaugePage(spacing: GaugeSpacing.section) {
                GaugeSection(title: "Отметка об инциденте") {
                    Text("После остановки отметьте сбой. Метка попадёт в журнал с текущим временем.")
                        .font(.subheadline)
                        .foregroundStyle(palette.muted)
                    Button("Отметить инцидент", systemImage: "flag") { Task { await markIncident() } }
                        .buttonStyle(GaugeActionStyle())
                        .disabled(working)
                        .accessibilityIdentifier("carplay-diagnostics-incident")
                }
                GaugeSection(title: "Выгрузка журнала") {
                    Picker("Период", selection: $period) {
                        ForEach(Period.allCases) { item in Text(item.title).tag(item) }
                    }
                    if period == .custom {
                        DatePicker("С", selection: $from)
                        DatePicker("По", selection: $through)
                    }
                    Button("Экспортировать JSON", systemImage: "square.and.arrow.up") { Task { await prepareExport() } }
                        .buttonStyle(GaugeActionStyle())
                        .disabled(working || (period == .custom && from > through))
                        .accessibilityIdentifier("carplay-diagnostics-export")
                    Text("Журнал хранится на iPhone. Новые записи постепенно вытесняют старые. Вызов ActivityKit фиксируется отдельно от фактического показа на магнитоле.")
                        .font(.footnote)
                        .foregroundStyle(palette.muted)
                }
                if working { ProgressView() }
                if let message { Text(message).font(.footnote) }
                if let error { Text(error).font(.footnote).foregroundStyle(palette.warning) }
            }
            .navigationTitle("Журнал CarPlay")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                }
            }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .json,
                      defaultFilename: "CarGauge-CarPlay") { result in
            if case .failure(let failure) = result { error = failure.localizedDescription }
            document = nil
        }
    }

    private func markIncident() async {
        working = true
        message = nil
        error = nil
        defer { working = false }
        let date = Date.now
        do {
            try await journal.markIncident(session: session, at: date)
            message = "Инцидент отмечен в \(date.formatted(date: .omitted, time: .standard))"
        } catch { self.error = error.localizedDescription }
    }

    private func prepareExport() async {
        working = true
        message = nil
        error = nil
        defer { working = false }
        let end = period == .custom ? through : Date.now
        let start = period.seconds.map { end.addingTimeInterval(-$0) } ?? from
        do {
            let report = try await journal.exportDocument(from: start, through: end)
            guard report.eventCount > 0 else {
                message = "За этот период в журнале нет записей."
                return
            }
            document = CarPlayJournalDocument(data: report.data)
            if report.droppedEvents > 0 {
                message = "В отчёте \(report.eventCount) событий. При ошибке записи потеряно \(report.droppedEvents)."
            } else {
                message = "Событий в отчёте — \(report.eventCount)."
            }
            exporting = true
        } catch { self.error = error.localizedDescription }
    }
}

private struct CarPlayJournalDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
