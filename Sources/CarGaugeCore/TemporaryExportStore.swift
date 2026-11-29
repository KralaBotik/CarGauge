import Foundation

/// Owns disposable copies prepared for the system share sheet. The archive stays outside this directory.
public actor TemporaryExportStore {
    public struct Lease: Identifiable, Sendable {
        public let url: URL
        public let expiresAt: Date
        fileprivate let directory: URL

        public var id: URL { directory }
    }

    private static let lifetime: TimeInterval = 30 * 60
    public static let shared = TemporaryExportStore(
        root: URL.temporaryDirectory.appendingPathComponent("CarGauge-exports", isDirectory: true),
        legacyRoot: URL.temporaryDirectory
    )

    private let root: URL
    private let legacyRoot: URL?
    private var sharingUntil: [String: Date] = [:]

    public init(root: URL, legacyRoot: URL? = nil) {
        self.root = root.standardizedFileURL
        self.legacyRoot = legacyRoot
    }

    public func reserve(filename: String, now: Date = .now) throws -> Lease {
        guard !filename.isEmpty, filename != ".", filename != "..",
              filename.utf8.allSatisfy({
                  (65...90).contains($0) || (97...122).contains($0) ||
                  (48...57).contains($0) || $0 == 45 || $0 == 46 || $0 == 95
              }) else { throw CocoaError(.fileWriteInvalidFileName) }
        purgeExpired(now: now)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        #if os(iOS)
        var excludedDirectory = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excludedDirectory.setResourceValues(values)
        #endif

        let seconds = now.timeIntervalSince1970.rounded(.down)
        guard let stamp = Int64(exactly: seconds), stamp >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let directory = root.appendingPathComponent("\(stamp)-\(UUID().uuidString)", isDirectory: true)
        #if os(iOS)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        #else
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        #endif
        return Lease(url: directory.appendingPathComponent(filename),
                     expiresAt: Date(timeIntervalSince1970: Double(stamp) + Self.lifetime),
                     directory: directory)
    }

    public func write(_ data: Data, to lease: Lease) throws {
        guard owns(lease) else { throw CocoaError(.fileWriteNoPermission) }
        #if os(iOS)
        try data.write(to: lease.url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: lease.url, options: .atomic)
        #endif
    }

    public func protect(_ lease: Lease) throws {
        guard owns(lease) else { throw CocoaError(.fileWriteNoPermission) }
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete],
                                              ofItemAtPath: lease.url.path)
        #endif
    }

    public func beginSharing(_ lease: Lease, now: Date = .now) -> Bool {
        guard owns(lease), now < lease.expiresAt, FileManager.default.fileExists(atPath: lease.url.path) else { return false }
        sharingUntil[lease.directory.path] = lease.expiresAt.addingTimeInterval(Self.lifetime)
        return true
    }

    public func release(_ lease: Lease) {
        guard owns(lease) else { return }
        sharingUntil.removeValue(forKey: lease.directory.path)
        try? FileManager.default.removeItem(at: lease.directory)
    }

    public func purgeExpired(now: Date = .now) {
        let fm = FileManager.default
        for directory in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [])) ?? [] {
            let name = directory.lastPathComponent
            guard let separator = name.firstIndex(of: "-"),
                  let stamp = Int64(name[..<separator]),
                  UUID(uuidString: String(name[name.index(after: separator)...])) != nil else { continue }
            let path = directory.standardizedFileURL.path
            if let deadline = sharingUntil[path], now < deadline { continue }
            sharingUntil.removeValue(forKey: path)
            let createdAt = Date(timeIntervalSince1970: Double(stamp))
            if createdAt > now || now.timeIntervalSince(createdAt) >= Self.lifetime {
                try? fm.removeItem(at: directory)
            }
        }

        // Removed in 0.9.3. Only the app's old UUID-named export directories are retired.
        if let legacyRoot {
            let prefix = "CarGauge-share-"
            for entry in (try? fm.contentsOfDirectory(at: legacyRoot, includingPropertiesForKeys: [])) ?? [] {
                let name = entry.lastPathComponent
                if name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil {
                    try? fm.removeItem(at: entry)
                }
            }
        }
    }

    private func owns(_ lease: Lease) -> Bool {
        lease.directory.deletingLastPathComponent().standardizedFileURL.path == root.path
    }
}
