import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum VehicleBackupError: LocalizedError, Equatable {
    case invalidArchive, incompatible, checksum, invalidDatabase, invalidPreferences, sizeLimit, insufficientSpace
    case activeSession, restartRequired, unsafeDestination

    public var errorDescription: String? {
        switch self {
        case .invalidArchive: "Не удалось прочитать формат резервной копии CarGauge."
        case .incompatible: "Эта версия копии или локальной истории не поддерживается."
        case .checksum: "Контрольная сумма копии не совпала."
        case .invalidDatabase: "В копии обнаружено повреждение таблиц или связей."
        case .invalidPreferences: "Копия содержит некорректные настройки."
        case .sizeLimit: "Файл выходит за пределы допустимого размера резервной копии."
        case .insufficientSpace: "Свободного места недостаточно для безопасного восстановления."
        case .activeSession: "Остановите измерение и дождитесь завершения записи поездки."
        case .restartRequired: "Откройте CarGauge заново, чтобы использовать восстановленные данные."
        case .unsafeDestination: "Для этой операции требуется новый локальный файл."
        }
    }
}

public struct StagedVehicleBackup: Sendable {
    let file: URL
    let preferences: VehicleBackupPreferences?
    public let createdAt: Date?
    public let databaseVersion: Int
    public let vehicleDataBytes: UInt64
    public var includesPreferences: Bool { preferences != nil }
}

enum VehicleBackupFile {
    private static let signature = Data("CGAUGEB1".utf8)
    private static let sqliteSignature = Data("SQLite format 3\0".utf8)
    private static let maximumManifest = 16_384
    private static let maximumDatabase: UInt64 = 8 * 1_024 * 1_024 * 1_024
    private static let chunk = 256 * 1_024

    private struct Manifest: Codable {
        let formatVersion: Int
        let databaseVersion: Int
        let createdAt: Date
        let length: UInt64
        let sha256: Data
        let preferences: VehicleBackupPreferences?
    }

    static func package(snapshot: URL, destination: URL, version: Int,
                        preferences: VehicleBackupPreferences?) throws {
        try preferences?.validate()
        let length = try fileSize(snapshot)
        guard length > 0, length <= maximumDatabase else { throw VehicleBackupError.sizeLimit }
        try preflightSpace(at: destination.deletingLastPathComponent(), bytes: length + 1_048_576)
        let reader = try FileHandle(forReadingFrom: snapshot)
        defer { try? reader.close() }
        let sha = try transfer(from: reader, length: length)
        try reader.seek(toOffset: 0)
        let manifest = Manifest(formatVersion: 1, databaseVersion: version, createdAt: .now,
                                length: length, sha256: sha, preferences: preferences)
        let manifestData = try JSONEncoder().encode(manifest)
        guard manifestData.count <= maximumManifest else { throw VehicleBackupError.sizeLimit }
        let parent = destination.deletingLastPathComponent()
        let temporary = parent.appending(path: ".CarGauge-Backup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let writer = try createProtectedFile(temporary)
        defer { try? writer.close() }
        try writer.write(contentsOf: signature)
        var manifestLength = UInt32(manifestData.count).bigEndian
        try writer.write(contentsOf: withUnsafeBytes(of: &manifestLength) { Data($0) })
        try writer.write(contentsOf: BackupDigest.bytes(manifestData))
        try writer.write(contentsOf: manifestData)
        guard try transfer(from: reader, to: writer, length: length) == sha else {
            throw VehicleBackupError.checksum
        }
        try writer.synchronize()
        try writer.close()
        // link(2) publishes the complete file and cannot replace an existing user file.
        guard link(temporary.path, destination.path) == 0 else { throw VehicleBackupError.unsafeDestination }
        syncDirectory(parent)
    }

    static func stage(source: URL, into directory: URL) throws -> StagedVehicleBackup {
        let length = try fileSize(source)
        guard length >= UInt64(sqliteSignature.count),
              length <= maximumDatabase + UInt64(maximumManifest + 44) else { throw VehicleBackupError.sizeLimit }
        try preflightSpace(at: directory, bytes: length + 1_048_576)
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        let prefix = try readExactly(signature.count, from: reader)
        let manifest: Manifest?
        if prefix == signature {
            let prefix = try readExactly(4, from: reader)
            let size = Int(prefix.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
            guard size > 0, size <= maximumManifest else { throw VehicleBackupError.invalidArchive }
            let expected = try readExactly(32, from: reader)
            let bytes = try readExactly(size, from: reader)
            guard BackupDigest.bytes(bytes) == expected else { throw VehicleBackupError.checksum }
            guard let decoded = try? JSONDecoder().decode(Manifest.self, from: bytes) else {
                throw VehicleBackupError.invalidArchive
            }
            guard decoded.formatVersion == 1 else { throw VehicleBackupError.incompatible }
            guard decoded.length <= maximumDatabase, decoded.length > 0,
                  decoded.length + UInt64(44 + size) == length,
                  decoded.sha256.count == 32, decoded.createdAt.timeIntervalSince1970.isFinite else {
                throw VehicleBackupError.invalidArchive
            }
            try decoded.preferences?.validate()
            manifest = decoded
        } else {
            try reader.seek(toOffset: 0)
            // Earlier CarGauge releases exported plain SQLite snapshots.
            guard try readExactly(sqliteSignature.count, from: reader) == sqliteSignature else {
                throw VehicleBackupError.invalidArchive
            }
            try reader.seek(toOffset: 0)
            manifest = nil
        }
        let prepared = directory.appending(path: ".CarGauge-Restore-\(UUID().uuidString).sqlite3")
        do {
            let writer = try createProtectedFile(prepared)
            defer { try? writer.close() }
            let hash = try transfer(from: reader, to: writer, length: manifest?.length ?? length)
            if let manifest, hash != manifest.sha256 { throw VehicleBackupError.checksum }
            if let trailing = try reader.read(upToCount: 1), !trailing.isEmpty { throw VehicleBackupError.invalidArchive }
            try writer.synchronize()
            try writer.close()
            let version = try VehicleBackupDatabase.validate(prepared)
            if let manifest, version != manifest.databaseVersion { throw VehicleBackupError.incompatible }
            return .init(file: prepared, preferences: manifest?.preferences, createdAt: manifest?.createdAt,
                         databaseVersion: version, vehicleDataBytes: manifest?.length ?? length)
        } catch {
            try? FileManager.default.removeItem(at: prepared)
            throw error
        }
    }

    static func fileSize(_ url: URL) throws -> UInt64 {
        guard url.isFileURL else { throw VehicleBackupError.unsafeDestination }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize, size >= 0 else {
            throw VehicleBackupError.unsafeDestination
        }
        return UInt64(size)
    }

    static func preflightSpace(at directory: URL, bytes: UInt64) throws {
        let properties = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        if let available = properties[.systemFreeSize] as? NSNumber, available.uint64Value < bytes {
            throw VehicleBackupError.insufficientSpace
        }
    }

    static func protectedDirectory(_ url: URL) throws {
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: attributes)
    }

    static func excludeFromSystemBackup(_ url: URL) throws {
        #if os(iOS)
        var directory = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        #endif
    }

    static func removeOldStaging(in directory: URL, now: Date = .now) {
        let old = now.addingTimeInterval(-48 * 3600)
        for entry in managedFiles(in: directory, prefix: ".CarGauge-Restore-",
                                  suffixes: [".sqlite3", ".sqlite3-wal", ".sqlite3-shm"]) where entry.date < old {
            try? FileManager.default.removeItem(at: entry.url)
        }
    }

    static func retireOldRestorePoints(in directory: URL, newest: URL) {
        let previous = managedFiles(in: directory, prefix: "CarGauge-before-restore-", suffixes: [".cargauge"])
            .filter { $0.url.lastPathComponent != newest.lastPathComponent }
            .sorted { $0.date > $1.date }
        for entry in previous.dropFirst() { try? FileManager.default.removeItem(at: entry.url) }
    }

    private static func managedFiles(in directory: URL, prefix: String, suffixes: [String])
        -> [(url: URL, date: Date)] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        return files.compactMap { url in
            let name = url.lastPathComponent
            guard name.hasPrefix(prefix), let suffix = suffixes.first(where: { name.hasSuffix($0) }),
                  name.count == prefix.count + 36 + suffix.count,
                  UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(suffix.count))) != nil,
                  let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                  values.isSymbolicLink == false, let date = values.contentModificationDate else { return nil }
            return (url, date)
        }
    }

    static func protectLiveDatabase(at database: URL) throws {
        #if os(iOS)
        let files = FileManager.default
        let type = FileProtectionType.completeUntilFirstUserAuthentication
        let paths = [database.deletingLastPathComponent().path, database.path, database.path + "-wal", database.path + "-shm"]
        for path in paths where files.fileExists(atPath: path) {
            try files.setAttributes([.protectionKey: type], ofItemAtPath: path)
        }
        #endif
    }

    private static func createProtectedFile(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw VehicleBackupError.unsafeDestination }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        #if os(iOS)
        do { try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                    ofItemAtPath: url.path) }
        catch { try? file.close(); throw error }
        #endif
        return file
    }

    static func syncDirectory(_ url: URL) {
        // On platforms which support directory fsync this also makes rename durable.
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return }
        _ = fsync(fd)
        _ = close(fd)
    }

    private static func transfer(from reader: FileHandle, to writer: FileHandle? = nil,
                                 length: UInt64) throws -> Data {
        var digest = BackupDigest()
        var consumed: UInt64 = 0
        while consumed < length {
            try Task.checkCancellation()
            let bytes = try readExactly(Int(min(UInt64(chunk), length - consumed)), from: reader)
            try writer?.write(contentsOf: bytes)
            digest.update(bytes)
            consumed += UInt64(bytes.count)
        }
        return digest.finish()
    }

    private static func readExactly(_ size: Int, from reader: FileHandle) throws -> Data {
        var result = Data()
        while result.count < size {
            guard let next = try reader.read(upToCount: size - result.count), !next.isEmpty else {
                throw VehicleBackupError.invalidArchive
            }
            result.append(next)
        }
        return result
    }
}
