import CarGaugeCore
import SwiftUI
import UniformTypeIdentifiers

struct VehicleBackupView: View {
    @ObservedObject var model: DashboardModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.gaugePalette) private var palette
    @State private var exportLease: TemporaryExportStore.Lease?
    @State private var sharing: TemporaryExportStore.Lease?
    @State private var staged: StagedVehicleBackup?
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var showsFiles = false
    @State private var confirmsExport = false
    @State private var confirmsRestore = false
    @State private var requiresRestart = false
    @State private var rollbackLink: URL?
    @State private var recoveryIssues: [ArchiveRecoveryIssue] = []

    private var archive: TelemetryArchive { model.drive.archive }

    var body: some View {
        NavigationStack {
            GaugePage(spacing: GaugeSpacing.section) {
                if requiresRestart {
                    GaugeSection(title: "Восстановление завершено") {
                        Text("Закройте и снова откройте CarGauge. После запуска приложение применит восстановленные настройки.")
                        if let rollbackLink {
                            ShareLink(item: rollbackLink) { Label("Сохранить прежнюю копию", systemImage: "square.and.arrow.up") }
                                .buttonStyle(GaugeActionStyle())
                        }
                    }
                    .accessibilityIdentifier("backup-restored-restart")
                } else {
                    backupOptions
                }
                if busy { ProgressView().frame(maxWidth: .infinity) }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(palette.warning)
                }
            }
            .navigationTitle("Резервные копии")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !requiresRestart { Button("Закрыть") { dismiss() }.disabled(busy) }
                }
            }
        }
        .interactiveDismissDisabled(busy || requiresRestart)
        .sheet(item: $sharing, onDismiss: finishSharing) { lease in
            ExportShareController(url: lease.url, complete: finishSharing)
        }
        .task {
            recoveryIssues = (try? await archive.recoveryIssues()) ?? []
        }
        .fileImporter(isPresented: $showsFiles, allowedContentTypes: [.data]) { result in
            Task { await choose(result) }
        }
        .confirmationDialog("Скопировать данные автомобиля и настройки?", isPresented: $confirmsExport) {
            Button("Создать копию") { Task { await exportBackup() } }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("В файле будут поездки, диагностика, записи обслуживания, чеки и настройки CarGauge. Храните его в защищённом месте.")
        }
        .alert("Восстановить локальную историю?", isPresented: $confirmsRestore, presenting: staged) { item in
            Button("Восстановить", role: .destructive) { Task { await restore(item) } }
            Button("Отмена", role: .cancel) { Task { await clearStaged() } }
        } message: { item in
            let size = ByteCountFormatter.string(fromByteCount: Int64(item.vehicleDataBytes), countStyle: .file)
            let date = item.createdAt?.formatted(date: .abbreviated, time: .shortened) ?? "дата копии неизвестна"
            Text("Проверенная копия · \(size) · \(date). \(item.includesPreferences ? "Настройки входят в копию." : "Текущие настройки сохранятся.") Перед заменой CarGauge сохранит прежнюю историю.")
        }
        .onDisappear {
            let saved = staged
            let unusedBackup = sharing == nil ? exportLease : nil
            Task {
                if let saved { await archive.discardStagedVehicleBackup(saved) }
                if let unusedBackup { await TemporaryExportStore.shared.release(unusedBackup) }
            }
        }
    }

    private var backupOptions: some View {
        VStack(alignment: .leading, spacing: GaugeSpacing.section) {
            GaugeSection(title: "Сохранить данные") {
                Text("Создайте один файл и сохраните его вне CarGauge, чтобы перенести историю на другое устройство.")
                    .foregroundStyle(palette.muted)
                if !recoveryIssues.isEmpty {
                    Text("Записей, требующих проверки: \(recoveryIssues.count). Файлы в карантине входят в копию.")
                        .foregroundStyle(palette.warning)
                    if recoveryIssues.contains(where: { $0.kind == "legacy_diagnostic_external" }) {
                        Text("Слишком большие или нестандартные старые файлы остаются в исходном каталоге.")
                            .foregroundStyle(palette.warning)
                    }
                    DisclosureGroup("Сохранённые исходники отчётов") {
                        ForEach(recoveryIssues.filter { $0.kind == "legacy_diagnostic_quarantine" }) { issue in
                            Button("Извлечь отчёт \(issue.reference.prefix(8))") {
                                Task { await shareQuarantined(issue) }
                            }
                        }
                    }
                }
                Button("Создать копию") { confirmsExport = true }
                    .buttonStyle(GaugeActionStyle())
                    .disabled(busy)
                    .accessibilityIdentifier("backup-create")
                if exportLease != nil {
                    Button("Сохранить файл копии", systemImage: "square.and.arrow.up") {
                        Task { await showShare() }
                    }
                    .buttonStyle(GaugeActionStyle())
                    .accessibilityIdentifier("backup-share")
                }
            }
            GaugeSection(title: "Восстановить данные") {
                Text("CarGauge проверит целостность файла и попросит подтвердить замену локальной истории.")
                    .foregroundStyle(palette.muted)
                if model.isRunning {
                    Text("Для восстановления остановите измерения.").foregroundStyle(palette.muted)
                    Button("Остановить измерения") { model.stop() }.buttonStyle(GaugeActionStyle())
                }
                Button("Выбрать файл") { showsFiles = true }
                    .buttonStyle(GaugeActionStyle())
                    .disabled(busy || model.isRunning)
                    .accessibilityIdentifier("backup-restore-choose")
            }
        }
    }

    private func exportBackup() async {
        busy = true
        errorMessage = nil
        defer { busy = false }
        var prepared: TemporaryExportStore.Lease?
        do {
            if let exportLease { await TemporaryExportStore.shared.release(exportLease) }
            exportLease = nil
            let lease = try await TemporaryExportStore.shared.reserve(filename: "CarGauge-backup.cargauge")
            prepared = lease
            try await model.createBackup(at: lease.url)
            recoveryIssues = try await archive.recoveryIssues()
            try await TemporaryExportStore.shared.protect(lease)
            exportLease = lease
        } catch {
            if let prepared { await TemporaryExportStore.shared.release(prepared) }
            errorMessage = error.localizedDescription
        }
    }

    private func showShare() async {
        guard let exportLease else { return }
        if await TemporaryExportStore.shared.beginSharing(exportLease) {
            sharing = exportLease
        } else {
            self.exportLease = nil
            await TemporaryExportStore.shared.release(exportLease)
            errorMessage = "Временная копия истекла. Создайте новый файл."
        }
    }

    private func finishSharing() {
        guard let lease = sharing else { return }
        sharing = nil
        if exportLease?.id == lease.id { exportLease = nil }
        Task { await TemporaryExportStore.shared.release(lease) }
    }

    private func shareQuarantined(_ issue: ArchiveRecoveryIssue) async {
        do {
            guard let data = try await archive.quarantinedDiagnostic(reference: issue.reference) else { return }
            let lease = try await TemporaryExportStore.shared.reserve(filename: "CarGauge-recovered-report.json")
            do {
                try await TemporaryExportStore.shared.write(data, to: lease)
                if await TemporaryExportStore.shared.beginSharing(lease) { sharing = lease }
                else { await TemporaryExportStore.shared.release(lease) }
            } catch {
                await TemporaryExportStore.shared.release(lease)
                throw error
            }
        } catch { errorMessage = error.localizedDescription }
    }

    private func choose(_ result: Result<URL, Error>) async {
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            let source = try result.get()
            let securityAccess = source.startAccessingSecurityScopedResource()
            defer { if securityAccess { source.stopAccessingSecurityScopedResource() } }
            await clearStaged()
            staged = try await archive.stageVehicleBackup(from: source)
            confirmsRestore = true
        } catch { errorMessage = error.localizedDescription }
    }

    private func restore(_ backup: StagedVehicleBackup) async {
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            rollbackLink = try await model.installBackup(backup)
            staged = nil
            requiresRestart = true
        } catch {
            await clearStaged()
            errorMessage = error.localizedDescription
        }
    }

    private func clearStaged() async {
        guard let staged else { return }
        self.staged = nil
        await archive.discardStagedVehicleBackup(staged)
    }
}
