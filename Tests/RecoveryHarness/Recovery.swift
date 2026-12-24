import CarGaugeCore
import Foundation

@main @MainActor struct Recovery {
  static func wait(seconds: Int, for check: () -> Bool) async throws {
    let until = ContinuousClock.now.advanced(by: .seconds(seconds))
    while !check() && ContinuousClock.now < until {
      try await Task.sleep(for: .milliseconds(100))
    }
    precondition(check(), "Expected condition not observed")
  }

  static func main() async throws {
    let adapter = UUID()
    let defaults = UserDefaults.standard
    defaults.set(true, forKey: "autoLiveActivity")
    precondition(
      AdapterPreferences(defaults: defaults).confirm(
        id: adapter, name: "test", coolant: Reading(92, at: .now), at: .now))
    defaults.set(
      try JSONEncoder().encode(AdapterStandby(adapter: adapter)),
      forKey: "carGauge.daily-standby.v1")
    let model = DashboardModel()
    let action = Task { try await model.resumeFromTripSignal() }
    try await wait(seconds: 5) { AdapterWait.latest?.active == true }
    AdapterWait.latest?.emit(.connected(BLETransport(targetID: adapter)))
    try await action.value
    precondition(model.isRunning && model.activityIsRunning)
    let first = model.coolant!.timestamp
    model.sceneChanged(active: false, background: true)
    model.sceneChanged(active: false, background: false)
    model.sceneChanged(active: true, background: false)
    try await wait(seconds: 6) { (model.coolant?.timestamp ?? .distantPast) > first }
    precondition(BLETransport.connects == 1 && model.activityIsRunning)
    model.sceneChanged(active: false, background: true)
    BLETransport.timeouts = 3
    for quickStep in 1...2 {
      try await wait(seconds: 15) {
        model.waitingForAdapter && model.standby?.recovery?.quickStep == quickStep
      }
      precondition(TelemetryPresentation.stale && model.coolant == nil)
      try await wait(seconds: 10) { model.standby?.delay(at: .now) == 0 }
      AdapterWait.latest?.emit(.connected(BLETransport(targetID: adapter)))
    }
    try await wait(seconds: 25) { model.waitingForAdapter && !model.isRunning }
    precondition(model.standby?.recoveringDrive == true && BLETransport.timeouts == 0)
    precondition(model.coolant == nil && model.supplementary == nil && TelemetryPresentation.stale)
    precondition(TelemetryPresentation.ends == 0 && model.activityIsRunning)
    // Let the real standby deadline elapse without any new app lifecycle event.
    try await wait(seconds: 19) { model.standby?.delay(at: .now) == 0 }
    let scenario = CommandLine.arguments.last!
    if scenario == "failed" || scenario == "late" {
      if scenario == "failed" {
        AdapterWait.latest?.emit(.failed(.connectFailed, 8))
      } else {
        BLETransport.delayReset = true
        AdapterWait.latest?.emit(.connected(BLETransport(targetID: adapter)))
        try await wait(seconds: 10) { model.waitingForAdapter && !BLETransport.delayReset }
      }
      let delay = model.standby?.delay(at: .now) ?? -1
      print(scenario, "second attempt delay", delay, "card", model.activityIsRunning)
      precondition(model.standby?.recovery?.attempt == 2 && (17...20).contains(delay))
      let until = model.standby?.notBefore
      for _ in 0..<4 {
        model.sceneChanged(active: false, background: false)
        model.sceneChanged(active: true, background: false)
        model.sceneChanged(active: false, background: true)
      }
      precondition(model.waitingForAdapter && model.standby?.notBefore == until)
      precondition(model.coolant == nil && model.activityIsRunning && TelemetryPresentation.stale)
      try await wait(seconds: 25) { model.standby?.delay(at: .now) == 0 }
    }
    AdapterWait.latest?.emit(.connected(BLETransport(targetID: adapter)))
    try await wait(seconds: 8) {
      model.standby?.phase == .driving && model.coolant?.isFresh(at: .now) == true
    }
    precondition(model.activityIsRunning && !TelemetryPresentation.stale)
    if scenario == "failed" {
      // A single RPM response is not enough to grant a new series.
      BLETransport.timeouts = 1
      try await wait(seconds: 7) { model.waitingForAdapter && !model.isRunning }
      let delay = model.standby?.delay(at: .now) ?? -1
      print("repeated loss: third attempt delay", delay)
      precondition(model.standby?.recovery?.attempt == 3 && (37...40).contains(delay))
      precondition(model.coolant == nil && model.activityIsRunning && TelemetryPresentation.stale)
      try await wait(seconds: 45) { model.standby?.delay(at: .now) == 0 }
      AdapterWait.latest?.emit(.connected(BLETransport(targetID: adapter)))
      try await wait(seconds: 8) { model.standby?.phase == .driving && !TelemetryPresentation.stale }
      try await wait(seconds: 40) { model.standby?.recovery == nil }
      precondition(model.activityIsRunning && model.isRunning && model.coolant?.isFresh(at: .now) == true)
    }
    if scenario == "normal" {
      BLETransport.warmTrip = true
      let monitor = model.drive.outside
      try await wait(seconds: 45) { monitor.responses.successes >= 1 && monitor.intake != nil }
      let optional: [DriveSignal] = [.load, .shortTrim, .longTrim, .oxygen1, .oxygen2]
      try await wait(seconds: 40) {
        optional.allSatisfy { model.drive.readings[$0]?.quality == .received }
      }
      precondition(model.drive.readings[.oxygen2]?.bytes == [0x85,0x80])
      print("PASS background DashboardModel + DriveMonitor received 0104 0106 0107 0114 0115 after BLE loss")
      precondition(model.drive.readings[.load]?.bytes == [0x32])
      precondition(monitor.current(at: .now)?.celsius == -18 && !monitor.confirmed)
      precondition(monitor.responses.lastSuccess?.ambientReply?.contains("41 46 16") == true)
      precondition(monitor.intake?.value == 28 && model.coolant?.isFresh(at: .now) == true)
      monitor.setMode(.obdOnly)
      precondition(!monitor.collectWeather && monitor.current(at: .now)?.source == .obd)
      monitor.setCompareCity(true)
      precondition(monitor.collectWeather && !monitor.locationEnabled)
      precondition(OutsideMonitor(defaults: defaults).compareCity)
      print("PASS background recovered 0146 + 010F with fresh coolant, forced unverified ECU and comparison")
    }
    precondition(TelemetryPresentation.requests == 1 && TelemetryPresentation.ends == 0)
    model.stop()
    try await wait(seconds: 3) { model.drive.outside.current(at: .now) == nil }
    precondition(model.standby?.phase == .paused && TelemetryPresentation.ends == 1)
    print("PASS", scenario, "DashboardModel background recovery, one card, manual stop (simulated transport)")
  }
}
