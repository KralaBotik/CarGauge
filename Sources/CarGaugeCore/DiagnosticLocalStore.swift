import Foundation

/// Compatibility journal for an interrupted scan and detached legacy reports.
public actor DiagnosticLocalStore {
    private let maximumBytes = 524_288
    private let quarantineBytes = 8 * 1_024 * 1_024
    private let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func save(_ report: DiagnosticReport) throws {
        guard report.source == "vehicle" else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(report)
        guard data.count <= maximumBytes else { throw StoreError.incompatible }
        let url = directory.appending(path: report.id.uuidString + ".json")
        if report.state == .running, let previous = try? read(url), previous.state != .running { return }
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        let marker = importedURL(report.id)
        if FileManager.default.fileExists(atPath: marker.path) { try FileManager.default.removeItem(at: marker) }
    }

    public func markImported(_ id: UUID) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data().write(to: importedURL(id), options: [.atomic, .completeFileProtection])
    }

    private func importedURL(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString + ".imported")
    }

    private func legacyURLs() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles])
            .filter { url in
                guard url.pathExtension == "json",
                      let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { return false }
                return !FileManager.default.fileExists(atPath: importedURL(id).path)
            }
    }

    public func reconcile(into archive: TelemetryArchive) async throws {
        for url in try legacyURLs() {
            let name = url.deletingPathExtension().lastPathComponent
            let data: Data
            do { data = try payload(url, limit: quarantineBytes) }
            catch StoreError.incompatible {
                try await archive.quarantineDiagnostic(name: name, bytes: nil)
                continue
            }
            guard let report = try? decode(data, name: name).recoveredAfterRestart() else {
                try await archive.quarantineDiagnostic(name: name, bytes: data)
                continue
            }
            try await archive.saveDiagnostic(report)
            if try payload(url, limit: quarantineBytes) == data { try markImported(report.id) }
        }
    }

    public func createBackup(in archive: TelemetryArchive, at destination: URL,
                             preferences: VehicleBackupPreferences) async throws {
        try await reconcile(into: archive)
        try await archive.exportVehicleBackup(at: destination, preferences: preferences)
    }

    private func read(_ url: URL) throws -> DiagnosticReport {
        try decode(payload(url, limit: maximumBytes), name: url.deletingPathExtension().lastPathComponent)
    }

    private func payload(_ url: URL, limit: Int) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, (0...limit).contains(size) else { throw StoreError.incompatible }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw StoreError.incompatible }
        return data
    }

    private func decode(_ data: Data, name: String) throws -> DiagnosticReport {
        guard !data.isEmpty, data.count <= maximumBytes else { throw StoreError.incompatible }
        let report = try JSONDecoder().decode(DiagnosticReport.self, from: data)
        guard report.schemaVersion == DiagnosticReport.currentSchema, report.source == "vehicle",
              UUID(uuidString: name) == report.id else {
            throw StoreError.incompatible
        }
        return report
    }

    enum StoreError: LocalizedError {
        case incompatible
        var errorDescription: String? { "Часть прежних отчётов нельзя прочитать. Исходные файлы сохранены." }
    }
}
