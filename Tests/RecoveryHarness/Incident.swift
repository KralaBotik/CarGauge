import Foundation
import CoreBluetooth
import CarGaugeCore

@main @MainActor struct Incident {
    static func until(_ seconds: Double, _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        precondition(condition())
    }
    // Block only this Linux harness's main executor, never the phone.
    static func suspendExecutor(_ duration: Double) { Thread.sleep(forTimeInterval: duration) }
    static func main() async throws {
        let id = UUID()
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: "autoLiveActivity")
        precondition(AdapterPreferences(defaults: defaults).confirm(id: id, name: "test", coolant: Reading(92, at: .now), at: .now))
        var plan = AdapterStandby(adapter: id)
        _ = plan.tripSignal(verified: id, running: false, at: Date() - 267)
        defaults.set(try JSONEncoder().encode(plan), forKey: "carGauge.daily-standby.v1")
        let model = DashboardModel()
        model.resumeMonitoringAtLaunch()
        let initial = CBCentralManager.latest!
        let waiter = initial.delegate as! AdapterWait
        let first = CBPeripheral(id)
        initial.cached = [first]
        waiter.centralManagerDidUpdateState(initial)
        first.state = .connected
        waiter.centralManager(initial, didConnect: first)
        try await until(6) { model.standby?.phase == .driving }
        model.sceneChanged(active: false, background: true)
        BLETransport.lossStep = 4
        try await until(16) { model.phase == .retrying || model.waitingForAdapter }
        let delay = Double(CommandLine.arguments.last!)!
        suspendExecutor(delay)
        try await Task.sleep(for: .milliseconds(94))
        let signal = Task { try await model.resumeFromTripSignal() }
        try await Task.sleep(for: .milliseconds(23))
        let manager = CBCentralManager.latest!
        let delegate = manager.delegate as! AdapterWait
        delegate.centralManagerDidUpdateState(manager) // transient empty cache
        let peer = CBPeripheral(id)
        manager.cached = [peer]
        for _ in 0..<45 {
            if peer.state == .connecting {
                peer.state = .connected
                delegate.centralManager(manager, didConnect: peer)
                break
            }
            if model.standby?.phase == .held { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let result = await signal.result
        try await Task.sleep(for: .milliseconds(200))
        let report = try await model.carPlayJournal.report(from: Date() - 500, through: .now)
        for e in report.events {
            print(e.date.timeIntervalSince1970, e.kind.rawValue, e.command ?? "-", e.reason?.rawValue ?? "-", e.code ?? 0)
        }
        print("signal", result, "phase", model.standby!.phase, "lookups", manager.lookups, "connects", BLETransport.connects)
        guard model.standby?.phase == .driving, model.coolant?.isFresh(at: .now) == true else { exit(1) }
        precondition(model.activityIsRunning && BLETransport.connects == 2 && manager.lookups >= 2)
        model.stop()
        print("PASS incident replay")
    }
}
