import Foundation
import CoreBluetooth
import CarGaugeCore

@main @MainActor struct VoltageGap {
    static func until(_ seconds: Double, _ check: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !check(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        precondition(check(), "Expected condition not observed")
    }

    static func prepare(_ manager: CBCentralManager, _ id: UUID) -> (AdapterWait, CBPeripheral) {
        let wait = manager.delegate as! AdapterWait
        let peer = CBPeripheral(id)
        manager.cached = [peer]
        wait.centralManagerDidUpdateState(manager)
        precondition(manager.delays.count == 1)
        return (wait, peer)
    }

    static func main() async throws {
        let parts = CommandLine.arguments[1].split(separator: "-")
        let gap = Double(parts[0])!
        let mode = parts.count == 1 ? "open" : String(parts[1])
        precondition(["open", "background", "early", "zero", "manual", "deadline", "log", "probe"].contains(mode))
        let id = UUID()
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: "autoLiveActivity")
        precondition(AdapterPreferences(defaults: defaults).confirm(id: id, name: "test", coolant: Reading(89, at: .now), at: .now))
        defaults.set(try JSONEncoder().encode(AdapterStandby(adapter: id)), forKey: "carGauge.daily-standby.v1")
        let model = DashboardModel()
        model.resumeMonitoringAtLaunch()
        var intent: Task<Void, Error>?
        if mode == "log" {
            intent = Task { try await model.resumeFromTripSignal() }
            try await until(2) { model.standby?.lastTripSignal != nil }
        } else {
            model.sceneChanged(active: true, background: false)
        }
        let initial = CBCentralManager.latest!
        let (first, original) = prepare(initial, id)
        original.state = .connected
        first.centralManager(initial, didConnect: original)
        try await intent?.value
        try await until(6) { model.standby?.phase == .driving && model.activityIsRunning && model.supplementary?.voltage != nil }
        if mode != "log" { model.sceneChanged(active: false, background: true) }
        if mode == "early" {
            BLETransport.onVoltageReturn = { model.sceneChanged(active: true, background: false) }
        }
        BLETransport.deadlineFired = mode == "deadline"
        BLETransport.zeroRPM = mode == "zero"
        BLETransport.stallVoltage = gap
        try await until(gap + 12) { BLETransport.voltageReturned && (model.waitingForAdapter || model.phase == .retrying) }
        guard model.waitingForAdapter else {
            print("FAIL: automatic drive recovery depends on a foreground task sleep")
            exit(1)
        }
        precondition(model.coolant == nil && model.supplementary == nil && BLETransport.wire.last == "ATRV")
        if mode == "log" {
            try await Task.sleep(for: .milliseconds(74))
            model.sceneChanged(active: false, background: false)
            try await Task.sleep(for: .milliseconds(119))
        }
        let pending = CBCentralManager.latest!
        let (wait, peer) = prepare(pending, id)
        if mode == "manual" {
            model.stop()
            peer.state = .connected
            wait.centralManager(pending, didConnect: peer)
            model.sceneChanged(active: true, background: false)
            precondition(!model.isRunning && !model.waitingForAdapter && model.standby?.phase == .paused)
            precondition(BLETransport.connects == 1 && TelemetryPresentation.ends == 1)
            print("PASS manual stop cancels pending and rejects late connection")
            return
        }
        try await Task.sleep(for: .milliseconds(45))
        peer.state = .disconnected
        // The build 28 export preserved a number, not an NSError domain.
        let error = mode == "log" ? NSError(domain: "Harness.Unrecorded", code: 1) : nil
        wait.centralManager(pending, didFailToConnect: peer, error: error)
        if mode == "probe" {
            // Exhaust the short sequence and reject the final parked request.
            // A one-shot foreground check belongs to this interrupted drive.
            for expected in [8, 15, 20, 40, 2100] {
                let manager = CBCentralManager.latest!
                let (owner, adapter) = prepare(manager, id)
                precondition(Int(manager.delays[0]) == expected)
                adapter.state = .disconnected
                owner.centralManager(manager, didFailToConnect: adapter, error: nil)
            }
            precondition(model.standby?.phase == .held && !model.history.isEmpty)
            let historyCount = model.history.count
            model.sceneChanged(active: true, background: false)
            let probe = CBCentralManager.latest!
            let (owner, adapter) = prepare(probe, id)
            precondition(probe.delays == [0])
            let offset = BLETransport.wire.count
            adapter.state = .connected
            owner.centralManager(probe, didConnect: adapter)
            guard model.history.count == historyCount else {
                print("FAIL: one-shot probe discarded the interrupted temperature history")
                exit(1)
            }
            try await until(14) { BLETransport.wire.dropFirst(offset).contains("ATRV") }
            let primary = BLETransport.wire.dropFirst(offset).prefix { $0 != "ATRV" }
            precondition(primary.filter { $0 == "010C" }.count >= 4 && primary.filter { $0 == "0105" }.count >= 4)
            precondition(model.standby?.phase == .driving && model.coolant?.isFresh(at: .now) == true)
            model.stop()
            print("PASS one-shot probe keeps temperature history and defers voltage")
            return
        }
        if mode == "log" { try await Task.sleep(for: .milliseconds(21)) }
        if mode != "background" && mode != "early" { model.sceneChanged(active: true, background: false) }
        try await Task.sleep(for: .milliseconds(150))
        let events = try await model.carPlayJournal.report(from: Date() - gap - 60, through: .now).events
        for e in events where ["engineEvidenceAge", "driveRevalidation", "voltageDeferred", "pendingError"].contains(e.kind.rawValue)
            || [.inactive, .bleError, .tripSignalReceived, .autonomyEngineObserved, .activityUpdateReturned, .obdTimeout, .linkReleased, .activityStale,
              .retryExhausted, .pollStopped, .activityEndRequested, .standbyDelayed, .pendingSubmitted,
              .pendingCompleted, .adapterRetryExhausted, .standbyHeld, .foreground, .driveRecoveryWaiting,
              .driveRecoveryRetry, .driveRecoveryFailed].contains(e.kind) {
            print(e.kind.rawValue, e.command ?? "-", e.reason?.rawValue ?? "-", e.code ?? 0)
        }
        let delay = Int(pending.delays[0])
        print("pause=\(Int(gap))s pending=\(delay)s afterFailure=\(model.standby!.phase.rawValue) cardEnds=\(TelemetryPresentation.ends)")
        precondition(events.contains { $0.kind == .obdTimeout && $0.command == "ATRV" && $0.reason == .timeout })
        precondition(events.contains { $0.kind == .pendingCompleted && $0.reason == .connectFailed })
        if mode == "log" {
            precondition(events.contains { $0.kind == .tripSignalReceived && $0.reason == .background })
            precondition(events.contains { $0.kind == .bleError && $0.code == 1 })
            precondition(events.filter { $0.kind == .foreground }.count == 1)
        }
        if mode == "zero" {
            precondition(model.standby?.phase == .held && delay == 2100)
            precondition(!model.isRunning && !model.waitingForAdapter && BLETransport.connects == 1)
            precondition(!events.contains { $0.kind == .autonomyEngineStopped || $0.kind == .driveRecoveryWaiting })
            print("PASS zero RPM suppresses revalidation without inventing confirmed shutdown")
            return
        }
        guard delay <= 2, model.waitingForAdapter, model.standby?.recoveringDrive == true,
              TelemetryPresentation.ends == 0, TelemetryPresentation.stale, model.activityIsRunning else {
            print("FAIL: interrupted drive not recoverable")
            exit(1)
        }
        if ProcessInfo.processInfo.environment["GAP_BASE"] == nil {
            precondition(events.contains { $0.kind == .obdTimeout && Double($0.code ?? 0) >= 1000 * gap })
            precondition(events.contains { $0.kind.rawValue == "engineEvidenceAge" && Double($0.code ?? 0) >= 1000 * gap })
            precondition(events.contains { $0.kind.rawValue == "driveRevalidation" } == (gap >= 10))
            precondition(events.contains { $0.kind.rawValue == "voltageDeferred" })
            let phase = mode == "deadline" ? "awaitingPrompt" : "settlingFrame"
            precondition(events.contains { $0.kind.rawValue == "bleExchangePhase" && $0.reason?.rawValue == phase
                && Double($0.code ?? 0) >= 1000 * gap - 1 })
            precondition(events.contains { $0.kind.rawValue == "bleDeadlineOverrun"
                && Double($0.code ?? 0) >= 1000 * (gap - 3) - 1 })
            precondition(events.contains { $0.kind.rawValue == "lastCoolantAge" && Double($0.code ?? 0) >= 1000 * gap - 1 })
        }
        let successor = CBCentralManager.latest!
        precondition(successor !== pending)
        let (second, next) = prepare(successor, id)
        // The previous central may still deliver a callback.
        peer.state = .connected
        wait.centralManager(pending, didConnect: peer)
        precondition(BLETransport.connects == 1 && model.coolant == nil)
        try await until(10) { model.standby!.delay(at: .now) == 0 }
        let offset = BLETransport.wire.count
        next.state = .connected
        second.centralManager(successor, didConnect: next)
        try await until(6) { model.standby?.phase == .driving && model.coolant?.isFresh(at: .now) == true }
        precondition(BLETransport.connects == 2 && model.activityIsRunning)
        precondition(TelemetryPresentation.requests == 1 && !TelemetryPresentation.stale)
        if mode == "background" {
            try await until(14) { BLETransport.wire.dropFirst(offset).contains("ATRV") }
            let beforeATRV = BLETransport.wire.dropFirst(offset).prefix { $0 != "ATRV" }
            precondition(beforeATRV.filter { $0 == "010C" }.count >= 4)
            precondition(beforeATRV.filter { $0 == "0105" }.count >= 4)
            precondition(!beforeATRV.contains("0142"))
        }
        let commands = Array(BLETransport.wire.dropFirst(offset).filter { $0.hasPrefix("01") || $0 == "ATRV" })
        precondition(Array(commands.prefix(2)) == ["0105", "010C"])
        model.stop()
        model.sceneChanged(active: false, background: true)
        model.sceneChanged(active: true, background: false)
        precondition(model.standby?.phase == .paused && !model.isRunning && TelemetryPresentation.ends == 1)
        print("PASS mode=\(mode) pause=\(Int(gap))s: fresh coolant and RPM, one card, manual pause respected")
    }
}
