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
        if argument == "delay" { try await rejectedDelay(); return }
        if argument == "delegates" { try await checkWait(); return }
        let id = UUID()
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: "autoLiveActivity")
        precondition(AdapterPreferences(defaults: defaults).confirm(id: id, name: "test", coolant: Reading(92, at: .now), at: .now))
        if argument.hasPrefix("foreground-") {
            try await foregroundCheck(id, scenario: argument)
            return
        }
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

extension Incident {
    /// Feed real delegates through all five failed pending connections and the
    /// final delayed request. A single foreground admission survives held.
    static func foregroundCheck(_ id: UUID, scenario: String) async throws {
        let defaults = UserDefaults.standard
        defaults.set(scenario != "foreground-disabled", forKey: "autoConnect")
        var plan = AdapterStandby(adapter: id)
        plan.manualStart()
        plan.engineObserved()
        precondition(plan.beginBackgroundRecovery(at: .now))
        defaults.set(try JSONEncoder().encode(plan), forKey: "carGauge.daily-standby.v1")
        let model = DashboardModel()
        model.resumeMonitoringAtLaunch()
        model.sceneChanged(active: false, background: true)

        func pending(_ delay: Double) -> (CBCentralManager, AdapterWait, CBPeripheral) {
            let central = CBCentralManager.latest!
            let waiter = central.delegate as! AdapterWait
            let peer = CBPeripheral(id)
            central.cached = [peer]
            waiter.centralManagerDidUpdateState(central)
            precondition(central.delays.count == 1 && abs(central.delays[0] - delay) < 1.1)
            return (central, waiter, peer)
        }
        for delay in [2.0, 8, 15, 20, 40] {
            let (central, waiter, peer) = pending(delay)
            peer.state = .disconnected
            waiter.centralManager(central, didFailToConnect: peer, error: nil)
        }
        let (old, waiter, oldPeer) = pending(2100)
        if scenario != "foreground-pending" {
            oldPeer.state = .disconnected
            waiter.centralManager(old, didFailToConnect: oldPeer, error: nil)
            precondition(model.standby?.phase == .held)
        }
        if scenario == "foreground-manual" { model.stop() }
        model.sceneChanged(active: true, background: false)
        if scenario == "foreground-disabled" || scenario == "foreground-manual" {
            precondition(!model.isRunning && !model.waitingForAdapter && BLETransport.connects == 0)
            precondition(CBCentralManager.latest === old && old.delegate == nil)
            print("PASS", scenario, "no wake")
            return
        }
        precondition(model.waitingForAdapter)
        let central: CBCentralManager
        let peer: CBPeripheral
        let delegate: AdapterWait
        if scenario == "foreground-pending" {
            precondition(old.cancellations == 1 && CBCentralManager.latest === old)
            oldPeer.state = .disconnected
            waiter.centralManager(old, didDisconnectPeripheral: oldPeer, error: nil)
            precondition(old.delays.last == 0 && old.delays.count == 2)
            (central, delegate, peer) = (old, waiter, oldPeer)
        } else {
            (central, delegate, peer) = pending(0)
            precondition(central !== old)
        }
        for _ in 0..<4 {
            model.sceneChanged(active: false, background: true)
            model.sceneChanged(active: true, background: false)
        }
        precondition(CBCentralManager.latest === central && BLETransport.connects == 0)
        if scenario == "foreground-failed" {
            BLETransport.failHandshake = true
        }
        peer.state = .connected
        delegate.centralManager(central, didConnect: peer)
        if scenario == "foreground-failed" {
            try await until(4) { model.standby?.phase == .held }
            model.sceneChanged(active: false, background: true)
            model.sceneChanged(active: true, background: false)
            precondition(!model.isRunning && !model.waitingForAdapter && BLETransport.connects == 1)
        } else {
            try await until(4) { model.standby?.phase == .driving && model.activityIsRunning }
            precondition(model.coolant?.isFresh(at: .now) == true && BLETransport.connects == 1)
        }
        try await Task.sleep(for: .milliseconds(80))
        let events = try await model.carPlayJournal.report(from: Date() - 60, through: .now).events
        precondition(events.filter { $0.kind == .foregroundProbe }.count == 1)
        model.stop()
        print("PASS", scenario, "one foreground admission, no competing connection")
    }
}

extension Incident {
    static func rejectedDelay() async throws {
        let id = UUID()
        let waiter = AdapterWait()
        var failures = 0
        var trace: [String] = []
        func submit(_ plan: AdapterStandby, domain: String) -> (CBCentralManager, CBPeripheral) {
            waiter.wait(for: plan) { event in
                switch event {
                case .failed: failures += 1
                case .trace(let kind, let reason, _):
                    if kind.rawValue == "pendingError" { trace.append(reason!.rawValue) }
                default: break
                }
            }
            let central = CBCentralManager.latest!
            let item = CBPeripheral(id)
            central.cached = [item]
            waiter.centralManagerDidUpdateState(central)
            precondition(central.delays.count == 1)
            item.state = .disconnected
            waiter.centralManager(central, didFailToConnect: item, error: NSError(domain: domain, code: 1))
            return (central, item)
        }
        var plan = AdapterStandby(adapter: id)
        plan.manualStart()
        plan.engineObserved()
        precondition(plan.beginBackgroundRecovery(at: .now))
        let (quick, item) = submit(plan, domain: CBErrorDomain)
        guard waiter.active && failures == 0 else {
            print("FAIL: invalid delay option exhausted a request without trying a safe undelayed connect")
            exit(1)
        }
        precondition(quick.delays == [2] && item.state == .disconnected)
        try await Task.sleep(for: .milliseconds(300))
        precondition(quick.delays.count == 1)
        try await until(4) { quick.delays == [2,0] }
        precondition(plan.delay(at: .now) == 0)
        item.state = .disconnected
        waiter.centralManager(quick, didFailToConnect: item, error: NSError(domain: CBErrorDomain, code: 1))
        precondition(!waiter.active && failures == 1 && quick.delays.count == 2)

        var parked = AdapterStandby(adapter: id)
        parked.release(at: .now, linkLost: false)
        let (sleeping, _) = submit(parked, domain: CBErrorDomain)
        precondition(sleeping.delays == [2100] && failures == 1)
        waiter.centralManagerDidUpdateState(sleeping)
        precondition(sleeping.delays.count == 1)
        precondition(parked.tripSignal(verified: id, running: false, at: .now) == .expedite)
        waiter.expedite(parked)
        precondition(sleeping.delays == [2100,0])
        waiter.cancel()
        plan.manualStart()
        plan.engineObserved()
        precondition(plan.beginBackgroundRecovery(at: .now))
        let (cancelled, _) = submit(plan, domain: CBErrorDomain)
        waiter.cancel()
        _ = submit(plan, domain: CBATTErrorDomain)
        _ = submit(plan, domain: "Harness.Other")
        precondition(failures == 3 && !waiter.active)
        precondition(trace == ["coreBluetooth","coreBluetooth","coreBluetooth","coreBluetooth","attError","otherDomain"])
        try await Task.sleep(for: .milliseconds(2150))
        precondition(cancelled.delays.count == 1)
        print("PASS delay rejected once, no early wake, explicit expedite, cancellation, equal codes in different domains")
    }
}
