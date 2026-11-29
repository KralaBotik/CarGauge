import Foundation
import Testing
@testable import CarGaugeCore

@Test func temporaryExportsAreRetiredAfterTransferAndAcrossRestart() async throws {
    let sandbox = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: sandbox) }
    let root = sandbox.appendingPathComponent("exports", isDirectory: true)
    let store = TemporaryExportStore(root: root, legacyRoot: sandbox)
    let now = Date(timeIntervalSince1970: 10_000)
    let payload = Data("private attachment bytes".utf8)
    let open = try await store.reserve(filename: "report.json", now: now)
    try await store.write(payload, to: open)
    #expect(await store.beginSharing(open, now: now))
    await store.purgeExpired(now: now.addingTimeInterval(1801))
    #expect(try Data(contentsOf: open.url) == payload)
    await store.release(open)
    #expect(!FileManager.default.fileExists(atPath: open.url.path))

    let abandoned = try await store.reserve(filename: "backup.cargauge", now: now)
    try await store.write(payload, to: abandoned)
    let unrelated = root.appendingPathComponent("keep")
    try payload.write(to: unrelated)
    let legacy = sandbox.appendingPathComponent("CarGauge-share-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: false)

    let reopened = TemporaryExportStore(root: root, legacyRoot: sandbox)
    await reopened.purgeExpired(now: now.addingTimeInterval(1799))
    #expect(FileManager.default.fileExists(atPath: abandoned.url.path))
    #expect(!FileManager.default.fileExists(atPath: legacy.path))
    await reopened.purgeExpired(now: now.addingTimeInterval(1800))
    #expect(!FileManager.default.fileExists(atPath: abandoned.url.path))
    #expect(try Data(contentsOf: unrelated) == payload)
}

@Test func invalidAndCancelledTemporaryExportsDoNotEscapeTheirLease() async throws {
    let sandbox = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: sandbox) }
    let store = TemporaryExportStore(root: sandbox)
    await #expect(throws: CocoaError.self) { try await store.reserve(filename: "../report.txt") }
    let pending = try await store.reserve(filename: "report.json")
    // A failed operation has no shareable asset, but its reservation is still cleaned up.
    #expect(!(await store.beginSharing(pending)))
    await store.release(pending)
    #expect(!FileManager.default.fileExists(atPath: pending.id.path))
    let valid = try await store.reserve(filename: "report.json")
    try await store.write(Data("report".utf8), to: valid)
    await store.release(valid)
    #expect(!(await store.beginSharing(valid)))
}
