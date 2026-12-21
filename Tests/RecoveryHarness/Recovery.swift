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
    try await wait(seconds: 25) { model.waitingForAdapter && !model.isRunning }
    precondition(model.standby?.recoveringDrive == true && BLETransport.timeouts == 0)
    precondition(model.coolant == nil && model.supplementary == nil && TelemetryPresentation.stale)
    precondition(TelemetryPresentation.ends == 0 && model.activityIsRunning)
    // Let the real standby deadline elapse without any new app lifecycle event.
    try await wait(seconds: 19) { model.standby?.delay(at: .now) == 0 }
    AdapterWait.latest?.emit(.connected(BLETransport(targetID: adapter)))
    try await wait(seconds: 8) {
      model.standby?.phase == .driving && model.coolant?.isFresh(at: .now) == true
    }
    precondition(model.activityIsRunning && !TelemetryPresentation.stale)
    precondition(TelemetryPresentation.requests == 1 && TelemetryPresentation.ends == 0)
    model.stop()
    precondition(model.standby?.phase == .paused && TelemetryPresentation.ends == 1)
    print("PASS DashboardModel background recovery, one card, manual stop (simulated transport)")
  }
}
