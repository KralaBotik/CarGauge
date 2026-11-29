import CarGaugeCore
import Foundation

/// Compatibility journal for an interrupted scan and detached legacy reports.
actor DiagnosticLocalStore {
    private let maximumBytes = 524_288
    private var directory: URL {
        URL.applicationSupportDirectory.appending(path: "VehicleDiagnostics", directoryHint: .isDirectory)
    }

    func save(_ report: DiagnosticReport) throws {
        guard report.source == "vehicle" else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(report)
        guard data.count <= maximumBytes else { throw StoreError.incompatible }
        let url = directory.appending(path: report.id.uuidString + ".json")
        if report.state == .running, let previous = try? read(url), previous.state != .running { return }
        try data.write(to: url, options: [.atomic, .completeFileProtection])
    }

    func markImported(_ id: UUID) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data().write(to: importedURL(id), options: [.atomic, .completeFileProtection])
    }

    private func importedURL(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString + ".imported")
    }

    func legacyURLs() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles])
            .filter { url in
                guard url.pathExtension == "json",
                      let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { return false }
                return !FileManager.default.fileExists(atPath: importedURL(id).path)
            }
    }

    func recover(_ url: URL) throws -> DiagnosticReport {
        try read(url).recoveredAfterRestart()
    }

    private func read(_ url: URL) throws -> DiagnosticReport {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, (1...maximumBytes).contains(size) else { throw StoreError.incompatible }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: maximumBytes + 1) ?? Data()
        guard !data.isEmpty, data.count <= maximumBytes else { throw StoreError.incompatible }
        let report = try JSONDecoder().decode(DiagnosticReport.self, from: data)
        guard report.schemaVersion == DiagnosticReport.currentSchema, report.source == "vehicle",
              UUID(uuidString: url.deletingPathExtension().lastPathComponent) == report.id else {
            throw StoreError.incompatible
        }
        return report
    }

    enum StoreError: LocalizedError {
        case incompatible
        var errorDescription: String? { "Часть прежних отчётов нельзя прочитать. Исходные файлы сохранены." }
    }
}
