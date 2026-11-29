import CarGaugeCore
import SwiftUI
import UniformTypeIdentifiers

struct VehicleBackupView: View {
    @ObservedObject var model: DashboardModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.gaugePalette) private var palette
    @State private var backupLink: URL?
    @State private var staged: StagedVehicleBackup?
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var showsFiles = false
    @State private var confirmsExport = false
    @State private var confirmsRestore = false
    @State private var requiresRestart = false
    @State private var rollbackLink: URL?
    @State private var retainedIssueCount = 0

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
        .task {
            retainedIssueCount = (try? await archive.recoveryIssues().count) ?? 0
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
            Task {
                if let saved { await archive.discardStagedVehicleBackup(saved) }
            }
        }
    }

    private var backupOptions: some View {
        VStack(alignment: .leading, spacing: GaugeSpacing.section) {
            GaugeSection(title: "Сохранить данные") {
                Text("Создайте один файл и сохраните его вне CarGauge, чтобы перенести историю на другое устройство.")
                    .foregroundStyle(palette.muted)
                if retainedIssueCount > 0 {
                    Text("Архив сохранил старые записи для проверки: \(retainedIssueCount). Исходные данные входят в копию.")
                        .foregroundStyle(palette.warning)
                }
                Button("Создать копию") { confirmsExport = true }
                    .buttonStyle(GaugeActionStyle())
                    .disabled(busy)
                    .accessibilityIdentifier("backup-create")
                if let backupLink {
                    ShareLink(item: backupLink) { Label("Сохранить файл копии", systemImage: "square.and.arrow.up") }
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
        do {
            let root = URL.temporaryDirectory.appending(path: "CarGauge-backup-exports", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
            let folder = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            let destination = folder.appending(path: "CarGauge.cargauge")
            try await model.ensurePersistedPreviousSurveys()
            try await archive.exportVehicleBackup(at: destination, preferences: .init(defaults: .standard))
            backupLink = destination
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
            guard !model.isRunning else { throw VehicleBackupError.activeSession }
            rollbackLink = try await archive.installVehicleBackup(backup, retaining: .init(defaults: .standard))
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
