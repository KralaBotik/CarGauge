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
        let argument = CommandLine.arguments.last!
        if argument == "delegates" { try await checkWait(); return }
        let id = UUID()
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: "autoLiveActivity")
        precondition(AdapterPreferences(defaults: defaults).confirm(id: id, name: "test", coolant: Reading(92, at: .now), at: .now))
        var plan = AdapterStandby(adapter: id)
        _ = plan.tripSignal(verified: id, running: false, at: Date() - 267)
        defaults.set(try JSONEncoder().encode(plan), forKey: "carGauge.daily-standby.v1")
        let model = DashboardModel()
        model.resumeMonitoringAtLaunch()
        if ["handshake", "join", "radio"].contains(argument) {
            BLETransport.dropRadio = argument == "radio"
            BLETransport.failHandshake = true
            var action: Task<Void, Error>?
            if argument != "join" {
                action = Task { try await model.resumeFromTripSignal() }
                try await until(2) { model.standby?.lastTripSignal != plan.lastTripSignal }
            }
            for attempt in 0...1 {
                let manager = CBCentralManager.latest!
                let delegate = manager.delegate as! AdapterWait
                let item = CBPeripheral(id)
                manager.cached = [item]
                if argument == "radio" && attempt == 1 {
                    manager.state = .poweredOff
                    delegate.centralManagerDidUpdateState(manager)
                    precondition(manager.delays.isEmpty && model.waitingForAdapter)
                    manager.state = .poweredOn
                }
                delegate.centralManagerDidUpdateState(manager)
                precondition(manager.delays.count == 1)
                if attempt == 1 { try await Task.sleep(for: .milliseconds(1050)) }
                item.state = .connected
                delegate.centralManager(manager, didConnect: item)
                if attempt == 0 {
                    if argument == "join" {
                        try await Task.sleep(for: .milliseconds(94))
                        action = Task { try await model.resumeFromTripSignal() }
                    }
                    try await until(4) { model.standby?.departureRetries == 1 && model.waitingForAdapter }
                    try await model.resumeFromTripSignal()
                }
            }
            try await action!.value
            precondition(model.standby?.phase == .driving && model.activityIsRunning)
            precondition(TelemetryPresentation.requests == 1 && BLETransport.connects == 2)
            model.stop()
            print("PASS", argument, "retried within one intent, duplicate signal ignored, one card")
            return
        }
        let initial = CBCentralManager.latest!
        let waiter = initial.delegate as! AdapterWait
        let first = CBPeripheral(id)
        initial.cached = [first]
        waiter.centralManagerDidUpdateState(initial)
        first.state = .connected
        waiter.centralManager(initial, didConnect: first)
        try await until(6) { model.standby?.phase == .driving }
        model.sceneChanged(active: false, background: true)
        BLETransport.onlyNoData = argument == "noData"
        BLETransport.lossStep = 4
        try await until(16) { model.phase == .retrying || model.waitingForAdapter }
        if argument == "noData" {
            try await Task.sleep(for: .milliseconds(250))
            let events = try await model.carPlayJournal.report(from: Date() - 90, through: .now).events
            precondition(events.filter { $0.kind == .obdError && $0.reason == .noData }.count == 4)
            precondition(events.contains { $0.kind == .linkReleased && $0.reason == .noData })
            precondition(!events.contains { $0.kind == .bleDisconnected })
            model.stop()
            print("PASS four NO DATA replies trigger local release without claiming BLE loss")
            return
        }
        let delay = Double(argument)!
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
        try result.get()
        precondition(report.events.contains { $0.kind == .bleDisconnected && $0.reason == .transport })
        precondition(!report.events.contains { $0.kind == .standbyHeld || $0.kind == .tripSignalReplaced })
        precondition(model.activityIsRunning && BLETransport.connects == 2 && manager.lookups >= 2)
        model.stop()
        print("PASS incident replay")
    }
}

extension Incident {
    static func checkWait() async throws {
        let id = UUID()
        let waiter = AdapterWait()
        var delivered = 0
        var errors: [CarPlayDiagnosticJournal.Reason] = []
        func start(_ plan: AdapterStandby) -> CBCentralManager {
            waiter.wait(for: plan) { event in
                switch event {
                case .failed(let reason, _): errors.append(reason)
                case .connected: delivered += 1
                default: break
                }
            }
            return CBCentralManager.latest!
        }
        var plan = AdapterStandby(adapter: id)
        plan.manualStart()
        plan.engineObserved()
        precondition(plan.beginBackgroundRecovery(at: .now))
        let pending = start(plan)
        let first = CBPeripheral(id)
        pending.cached = [first]
        waiter.centralManagerDidUpdateState(pending)
        precondition(pending.delays == [2])
        precondition(plan.tripSignal(verified: id, running: false, at: Date() + 170) == .awaitAdapter)
        waiter.update(plan)
        precondition(pending.cancellations == 0 && pending.delays == [2])
        first.state = .disconnected
        waiter.centralManager(pending, didFailToConnect: first, error: nil)
        precondition(errors == [.connectFailed] && !waiter.active)

        plan = AdapterStandby(adapter: id)
        plan.release(at: .now, linkLost: false)
        let manager = start(plan)
        manager.state = .unknown
        precondition(plan.tripSignal(verified: id, running: false, at: .now) == .expedite)
        waiter.expedite(plan)
        let restored = CBPeripheral(id)
        restored.state = .connecting
        waiter.centralManager(manager, willRestoreState: [CBCentralManagerRestoredStatePeripheralsKey: [restored]])
        manager.state = .poweredOn
        waiter.centralManagerDidUpdateState(manager)
        precondition(manager.cancellations == 1 && manager.delays.isEmpty)
        first.state = .connected
        waiter.centralManager(pending, didConnect: first)
        precondition(delivered == 0)
        restored.state = .disconnected
        waiter.centralManager(manager, didDisconnectPeripheral: restored, error: nil)
        precondition(manager.delays == [0])
        waiter.centralManager(manager, didFailToConnect: restored, error: nil)
        waiter.centralManager(manager, didConnect: first)
        precondition(delivered == 0 && waiter.active)
        restored.state = .connected
        waiter.centralManager(manager, didConnect: restored)
        waiter.centralManager(manager, didConnect: restored)
        precondition(delivered == 1 && !waiter.active)

        let retiring = start(plan)
        let oldPeer = CBPeripheral(id)
        oldPeer.state = .connecting
        retiring.cached = [oldPeer]
        waiter.centralManagerDidUpdateState(retiring)
        precondition(retiring.delays.isEmpty && retiring.cancellations == 0)
        oldPeer.state = .disconnected
        try await until(2) { retiring.delays == [0] }
        waiter.cancel()

        let radio = start(plan)
        for state in [CBManagerState.poweredOff, .resetting, .poweredOn] {
            radio.state = state
            waiter.centralManagerDidUpdateState(radio)
        }
        let linked = CBPeripheral(id)
        linked.state = .connected
        radio.linked = [CBPeripheral(UUID()), linked]
        try await until(2) { radio.delays == [0] }
        precondition(delivered == 1 && radio.lookups == 2)
        linked.state = .connected
        waiter.centralManager(radio, didConnect: linked)
        precondition(delivered == 2)

        for state in [CBManagerState.unauthorized, .unsupported] {
            let permanent = start(plan)
            permanent.state = state
            waiter.centralManagerDidUpdateState(permanent)
            precondition(!waiter.active)
        }
        precondition(errors == [.connectFailed, .radioUnauthorized, .radioUnsupported])
        let missing = start(plan)
        waiter.centralManagerDidUpdateState(missing)
        waiter.cancel()
        try await Task.sleep(for: .milliseconds(600))
        precondition(missing.lookups == 1 && !waiter.active)
        print("PASS pending before suspension, delayed restoration, retirement, stale callbacks, permissions and cancellation")
    }
}
