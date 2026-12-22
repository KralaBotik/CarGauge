import CarGaugeCore
// Linux-only framework substitutes. All session decisions run in App/DashboardModel.swift.
import Foundation

extension URL {
  static let applicationSupportDirectory = URL(
    fileURLWithPath: FileManager.default.currentDirectoryPath
  )
  .appending(path: "runtime-\(UUID().uuidString)")
}
@MainActor final class VehicleServicePortal {
  init(archive: TelemetryArchive, testData: Bool) {}
  func refresh() async {}
}
@MainActor enum CarPlayRuntimeJournal {
  static let journal = CarPlayDiagnosticJournal(
    directory: URL.applicationSupportDirectory.appending(path: "Journal"),
    appVersion: "recovery-test", osVersion: "Linux")
}
@MainActor final class BLETransport: OBDTransport {
  enum Diagnostic { case poweredOff, unauthorized, unavailable, unsupportedProfile, empty }
  var diagnosticDetail: Diagnostic = .empty
  var radioDidPowerOn: (@MainActor () -> Void)?
  var didReportBluetoothError: ((Int) -> Void)?
  var connectedName: String? = "sim"
  var selectedID: UUID?
  var allowsUnfilteredScan = false
  var allowsSelectionScanning = true
  var restoreOnNewConnection = false
  var isClosed = false
  var permitsAutomaticRetry = true
  var radioIsPoweredOn = true

  static var delayReset = false
  static var timeouts = 0
  static var connects = 0
  static var disconnects = 0

  let adapter = SimulatedTransport(latency: .milliseconds(5), telemetryProfile: true)
  init(targetID: UUID? = nil) { selectedID = targetID }
  func select(_ id: UUID) -> Bool {
    selectedID = id
    return true
  }
  func discover(extended: Bool = false, evidenceTarget: UUID? = nil) {}
  func cancelDiscovery() {}
  func connect() async throws {
    Self.connects += 1
    try await adapter.connect()
  }
  func disconnect() {
    Self.disconnects += 1
    isClosed = true
    adapter.disconnect()
  }
  func exchange(_ command: String, timeout: TimeInterval) async throws -> String {

    if Self.delayReset && command == "ATZ" {
      Self.delayReset = false
      // Simulate delivery after a suspended deadline task and callback queue.
      try await Task.sleep(for: .seconds(timeout + 0.25))
    }
    if Self.timeouts > 0 {
      Self.timeouts -= 1
      throw OBDError.timeout
    }
    if command == "0146" { return "41 46 16\r>" }
    let reply = try await adapter.exchange(command, timeout: timeout)

    return reply
  }
}
@MainActor final class AdapterWait {
  enum Event {
    case restored, waiting, radioOff, unavailable
    case failed(Int?)
    case connected(BLETransport)
  }
  static var latest: AdapterWait?
  static var expedited = 0
  func expedite(_ plan: AdapterStandby) { Self.expedited += 1 }
  private var callback: ((Event) -> Void)?
  var active: Bool { callback != nil }
  func wait(for plan: AdapterStandby?, event: @escaping (Event) -> Void) {
    guard plan?.phase == .waiting else { return }
    Self.latest = self
    callback = event
    event(.waiting)
  }
  func emit(_ event: Event) {
    let c = callback
    callback = nil
    c?(event)
  }
  func cancel() { callback = nil }
}
@MainActor final class TelemetryPresentation {
  weak var outside: OutsideMonitor?
  enum Event { case started, submitting, updateReturned, stale, ended, observedEnd, dismissed }
  var measurementSession = UUID()
  var onEvent: ((Event, UInt64, UUID, Date?) -> Void)?
  var showsDiagnostics = false
  var isForeground = false
  var groupIsAvailable: Bool { false }
  var hasActivity: Bool { hasActiveHandle }
  static var stale = false
  static var ends = 0
  var hasActiveHandle = false

  var canRequestFromSystemControl: Bool { !hasActivity }
  func bindActivity(to adapter: UUID?) {}
  func setLinkStatus(ble: String, obd: String) {}
  func cleanUpPreviousRun(recovering adapter: UUID?) {}
  func startActivity(
    source: DataSource, latestSample: @escaping @MainActor () -> (Reading, ThermalLevel, CoolantBadge?)?,
    onDeferredResult: @escaping @MainActor (Error?) -> Void
  ) throws {
    Self.requests += 1
    hasActiveHandle = true
  }
  static var requests = 0

  func requestFromSystemControl(coolant: Reading, level: ThermalLevel, badge: CoolantBadge?) throws {
    Self.requests += 1

    hasActiveHandle = true
  }
  func endActivity() {
    if hasActiveHandle { Self.ends += 1 }
    hasActiveHandle = false
  }
  func publish(coolant: Reading, source: DataSource, level: ThermalLevel, badge: CoolantBadge?) { Self.stale = false }
  func publishActivityIfDue(force: Bool = false) {}
  func markActivityStale() { if hasActiveHandle { Self.stale = true } }
  func markTemperatureUnavailable() {}
  func resetMeasurements() {}
  func clearWidget() {}
  static func controlFailureReason(_ error: Error) -> CarPlayDiagnosticJournal.Reason {
    .interrupted
  }
  static func isRetryableStartError(_ error: any Error) -> Bool { false }
}
