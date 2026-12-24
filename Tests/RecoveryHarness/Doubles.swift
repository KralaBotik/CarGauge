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
#if canImport(CoreBluetooth)
import CoreBluetooth
#else
@MainActor enum CarPlayRuntimeJournal {
  static let journal = CarPlayDiagnosticJournal(
    directory: URL.applicationSupportDirectory.appending(path: "Journal"),
    appVersion: "recovery-test", osVersion: "Linux")
}
#endif
@MainActor final class BLETransport: OBDTransport {
  enum Diagnostic { case poweredOff, resetting, unauthorized, unavailable, unsupportedProfile, empty }
  var diagnosticDetail: Diagnostic = .empty
  var radioDidPowerOn: (@MainActor () -> Void)?
  #if !LEGACY_GAP
  var exchangeProgress: BLEExchangeProgress?
  #endif
  var didReportBluetoothError: ((Int) -> Void)?
  var connectedName: String? = "sim"
  var selectedID: UUID?
  var allowsUnfilteredScan = false
  var allowsSelectionScanning = true
  var restoreOnNewConnection = false
  var isClosed = false
  var didObserveDisconnect = false
  var permitsAutomaticRetry = true
  var radioIsPoweredOn = true

  static var delayReset = false
  #if canImport(CoreBluetooth)
  private static func blockExecutor(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }
  static let knownServices = ["18F0"]
  static var stallVoltage: Double?
  static var voltageReturned = false
  static var deadlineFired = false
  static var onVoltageReturn: (() -> Void)?
  static var wire: [String] = []
  static var zeroRPM = false
  static var lossStep = 0
  static var onlyNoData = false
  static var failHandshake = false
  static var dropRadio = false
  private var adopted = false
  func adoptConnectedPeripheral(_ device: CBPeripheral, central: CBCentralManager) -> Bool {
    guard selectedID == device.identifier, device.state == .connected else { return false }
    central.delegate = nil
    adopted = true
    return true
  }
  #endif
  static var timeouts = 0
  static var warmTrip = false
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
    #if canImport(CoreBluetooth)
    if !adopted { try await Task.sleep(for: .seconds(2)) }
    #endif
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
    #if canImport(CoreBluetooth)
    Self.wire.append(command)
    if command == "010C" && Self.zeroRPM { return "41 0C 00 00\r>" }
    if command == "ATRV", let gap = Self.stallVoltage {
      Self.stallVoltage = nil
      // Only the harness stalls the executor. Return a well-formed response
      // after its deadline to exercise the real ELM327Client time check.
      #if !LEGACY_GAP
      exchangeProgress = BLEExchangeProgress(timeout: timeout)
      exchangeProgress?.note(.wrote(ack: true))
      exchangeProgress?.note(.acknowledged)
      if !Self.deadlineFired { exchangeProgress?.note(.prompt) }
      #endif
      Self.blockExecutor(gap)
      #if !LEGACY_GAP
      exchangeProgress?.note(.delivered)
      #endif
      Self.voltageReturned = true
      Self.onVoltageReturn?()
      Self.onVoltageReturn = nil
      if Self.deadlineFired {
        isClosed = true
        throw OBDError.timeout
      }
      return "14.1V\r>"
    }
    if Self.failHandshake {
      Self.failHandshake = false
      try await Task.sleep(for: .milliseconds(350))
      if Self.dropRadio {
        diagnosticDetail = .poweredOff
        permitsAutomaticRetry = false
        isClosed = true
        throw OBDError.adapter("Bluetooth off")
      }
      throw OBDError.timeout
    }
    if command == "0105", Self.lossStep > 0 {
      Self.lossStep -= 1
      if Self.lossStep == 0 && !Self.onlyNoData { didObserveDisconnect = true; isClosed = true; throw OBDError.disconnected }
      return "NO DATA\r>"
    }
    #endif
    if Self.timeouts > 0 {
      Self.timeouts -= 1
      throw OBDError.timeout
    }
    if Self.warmTrip {
      switch command {
      case "0105": return "41 05 80\r>"
      case "0106": return "41 06 82\r>"
      case "0107": return "41 07 81\r>"
      case "0114": return "41 14 74 80\r>"
      case "0115": return "41 15 85 80\r>"
      default: break
      }
    }
    if command == "0104" { return "41 04 32\r>" }
    if command == "0146" { return "41 46 16\r>" }
    let reply = try await adapter.exchange(command, timeout: timeout)

    return reply
  }
}
#if !canImport(CoreBluetooth)
@MainActor final class AdapterWait {
  enum Event {
    case restored, waiting
    case failed(CarPlayDiagnosticJournal.Reason, Int?)
    case trace(CarPlayDiagnosticJournal.Kind, CarPlayDiagnosticJournal.Reason?, Int?)
    case connected(BLETransport)
  }
  static var latest: AdapterWait?
  static var expedited = 0
  func update(_ plan: AdapterStandby) {}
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
#endif
@MainActor final class TelemetryPresentation {
  weak var outside: OutsideMonitor?
  #if LEGACY_GAP
  enum Event { case started, submitting, updateReturned, stale, ended, observedEnd, dismissed }
  #else
  enum Event { case started, submitting, updateReturned, stale, systemStale, ended, observedEnd, dismissed }
  #endif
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
  #if LEGACY_GAP
  func cleanUpPreviousRun(recovering adapter: UUID?) {}
  #else
  func cleanUpPreviousRun(recovering plan: AdapterStandby?, verified: UUID?) {}
  #endif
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
  func publishActivityIfDue(force: Bool = false) {
    #if canImport(CoreBluetooth)
    if hasActiveHandle, BLETransport.stallVoltage != nil {
      onEvent?(.updateReturned, 1, measurementSession, .now)
    }
    #endif
  }
  func markActivityStale() {
    if hasActiveHandle && !Self.stale {
      Self.stale = true
      onEvent?(.stale, 1, measurementSession, nil)
    }
  }
  func markTemperatureUnavailable() {}
  func resetMeasurements() {}
  func clearWidget() {}
  static func controlFailureReason(_ error: Error) -> CarPlayDiagnosticJournal.Reason {
    .interrupted
  }
  static func isRetryableStartError(_ error: any Error) -> Bool { false }
}
