import CarGaugeCore
@preconcurrency import CoreBluetooth
import Foundation

@MainActor enum CarPlayRuntimeJournal {
    static let journal = CarPlayDiagnosticJournal(
        directory: URL.applicationSupportDirectory.appending(path: "CarPlayDiagnostics", directoryHint: .isDirectory),
        appVersion: [Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                     Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String]
            .compactMap { $0 }.joined(separator: "+"),
        osVersion: ProcessInfo.processInfo.operatingSystemVersionString)
}

/// Owns only a system pending connect. A connected central is handed to the
/// regular transport, which is the sole owner of discovery and ELM commands.
@MainActor final class AdapterWait: NSObject {
    static let identifier = "CarGauge.autonomous-probe.v1"
    enum Event {
        case restored, waiting, connected(BLETransport)
        case failed(CarPlayDiagnosticJournal.Reason, Int?)
        case trace(CarPlayDiagnosticJournal.Kind, CarPlayDiagnosticJournal.Reason?, Int?)
    }

    private var central: CBCentralManager?
    private var device: CBPeripheral?
    private var request: AdapterStandby?
    private var submitted = false
    private var cancelling = false
    private var expediteRequested = false
    private var restoredConnection = false
    private var submittedAt: ContinuousClock.Instant?
    private var usedDelayOption = false
    private var delayRejected = false
    private var deferredSubmission: Task<Void, Never>?
    private var recheck: Task<Void, Never>?
    private var checks = 0
    private var emit: ((Event) -> Void)?
    private var retiringTrial = false
    private var deferredEarlyConnection = false
    private let trial = URL.applicationSupportDirectory.appending(path: "CarPlayAutonomy/Trial.json")

    var active: Bool { central != nil }

    func wait(for plan: AdapterStandby?, event: @escaping (Event) -> Void) {
        guard central == nil else { return }
        // Recreate the same central after an upgrade to cancel a legacy ticket.
        // Old one-shot consent never authorizes continuous monitoring.
        retiringTrial = FileManager.default.fileExists(atPath: trial.path)
        guard plan?.phase == .waiting || retiringTrial else { return }
        request = plan?.phase == .waiting ? plan : nil
        emit = event
        central = CBCentralManager(delegate: self, queue: .main, options: [
            CBCentralManagerOptionRestoreIdentifierKey: Self.identifier,
            CBCentralManagerOptionShowPowerAlertKey: false
        ])
    }

    /// Update the *same* restoration central. A restored .connecting may
    /// still carry the old 35-minute delay even after process eviction.
    func update(_ plan: AdapterStandby) {
        guard plan.adapter == request?.adapter, plan.phase == .waiting else { return }
        request = plan
        if delayRejected, plan.delay(at: .now) == 0, let central { resolve(central) }
    }

    func expedite(_ plan: AdapterStandby) {
        guard plan.adapter == request?.adapter, plan.phase == .waiting,
              let central else { return }
        request = plan
        expediteRequested = true
        resetChecks()
        resolve(central)
    }

    func cancel() {
        if let device, let central, central.state == .poweredOn, !cancelling,
           submitted || restoredConnection {
            central.cancelPeripheralConnection(device)
        }
        central?.delegate = nil
        clear()
    }

    private func clear() {
        deferredSubmission?.cancel()
        deferredSubmission = nil
        delayRejected = false
        usedDelayOption = false
        request = nil
        expediteRequested = false
        restoredConnection = false
        submittedAt = nil
        cancelling = false
        resetChecks()
        emit = nil
        central = nil
        device = nil
        submitted = false
        deferredEarlyConnection = false
    }

    private func fail(_ reason: CarPlayDiagnosticJournal.Reason, _ code: Int? = nil) {
        let callback = emit
        let notify = request != nil
        cancel()
        if notify { callback?(.failed(reason, code)) }
    }

    private func resetChecks() {
        recheck?.cancel()
        recheck = nil
        checks = 0
    }

    // Only re-read local CoreBluetooth state. Never scan or reconnect in a loop.
    // These timers are opportunistic when suspended. A new external signal may
    // also expedite a pending request, with the same central and target.
    private func checkLater(_ manager: CBCentralManager, reason: CarPlayDiagnosticJournal.Reason) {
        guard recheck == nil else { return }
        let intervals = [0.5, 1.0, 2.5, 5.0]
        guard checks < intervals.count else { fail(reason); return }
        let delay = intervals[checks]
        checks += 1
        emit?(.trace(.adapterLookupRetry, reason, Int(delay * 1000)))
        recheck = Task { [weak self, weak manager] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled, let self, let manager, self.central === manager else { return }
            self.recheck = nil
            self.resolve(manager)
        }
    }

    private func retire(_ item: CBPeripheral, on manager: CBCentralManager) {
        guard !cancelling else { return }
        expediteRequested = false
        restoredConnection = false
        submittedAt = nil
        cancelling = true
        submitted = false
        emit?(.trace(.pendingCancelled, .retiringConnection, item.state.rawValue))
        manager.cancelPeripheralConnection(item)
        checkLater(manager, reason: .retiringConnection)
    }

    private func retired() {
        cancelling = false
        submitted = false
        resetChecks()
        emit?(.trace(.pendingRetired, nil, nil))
    }

    // Only after the OS explicitly rejects a delayed request. A local
    // deadline is opportunistic under suspension. Never wake the parked
    // adapter early, and never retry an optionless refusal in this slot.
    private func waitWithoutOption(_ manager: CBCentralManager, delay: TimeInterval) {
        guard deferredSubmission == nil else { return }
        deferredSubmission = Task { [weak self, weak manager] in
            do { try await Task.sleep(for: .seconds(delay), clock: .continuous) }
            catch { return }
            guard !Task.isCancelled, let self, let manager, self.central === manager else { return }
            self.deferredSubmission = nil
            guard let request = self.request, request.delay(at: .now) == 0 else {
                self.fail(.pendingTimeout)
                return
            }
            self.resolve(manager)
        }
    }

    private func resolve(_ manager: CBCentralManager) {
        guard manager === central, manager.state == .poweredOn else { return }
        if retiringTrial {
            retiringTrial = false
            // Retire just the obsolete connection request, not the journal.
            try? FileManager.default.removeItem(at: trial)
        }
        guard let request else { cancel(); return }
        if device == nil {
            if let cached = manager.retrievePeripherals(withIdentifiers: [request.adapter])
                .first(where: { $0.identifier == request.adapter }) {
                device = cached
                emit?(.trace(.adapterLookup, .cachedPeripheral, cached.state.rawValue))
            } else if let linked = manager.retrieveConnectedPeripherals(withServices: BLETransport.knownServices)
                .first(where: { $0.identifier == request.adapter }) {
                device = linked
                emit?(.trace(.adapterLookup, .connectedPeripheral, linked.state.rawValue))
            } else {
                emit?(.trace(.adapterLookup, .peripheralMissing, checks))
                checkLater(manager, reason: .peripheralMissing)
                return
            }
        }
        guard let known = device, known.identifier == request.adapter else { fail(.invalidHandoff); return }
        if cancelling {
            guard known.state == .disconnected else {
                checkLater(manager, reason: .retiringConnection)
                return
            }
            retired()
        }
        // A trip intent can precede both willRestoreState and poweredOn.
        if expediteRequested && ((known.state == .connecting && (submitted || restoredConnection))
                                  || (submitted && known.state == .disconnected)) {
            retire(known, on: manager)
            return
        }
        switch known.state {
        case .connected where restoredConnection:
            transfer(known, on: manager)
        case .connecting where restoredConnection:
            resetChecks()
            if !submitted { emit?(.waiting) }
            submitted = true
        case .connecting, .disconnecting:
            if !submitted { checkLater(manager, reason: .retiringConnection) }
        case .connected, .disconnected:
            // A system connection is not our local connection. Wait for
            // didConnect even for a peer returned as already connected.
            guard !submitted else { return }
            resetChecks()
            restoredConnection = false
            expediteRequested = false
            let delay = request.delay(at: .now)
            if delayRejected {
                if delay > 0 { waitWithoutOption(manager, delay: delay); return }
                if request.recoveringDrive, request.recovery?.remaining(at: .now) == 0 {
                    fail(.pendingTimeout)
                    return
                }
            }
            deferredSubmission?.cancel()
            deferredSubmission = nil
            submitted = true
            usedDelayOption = delay > 0
            let seconds = Int(delay.rounded(.up))
            let options: [String: Any]? = usedDelayOption
                ? [CBConnectPeripheralOptionStartDelayKey: NSNumber(value: seconds)] : nil
            submittedAt = .now
            emit?(.trace(.pendingSubmitted, nil, seconds))
            manager.connect(known, options: options)
            emit?(.waiting)
        @unknown default: fail(.peripheralStateUnknown)
        }
    }

    private func logElapsed(_ reason: CarPlayDiagnosticJournal.Reason?) {
        guard let submittedAt else { return }
        let t = submittedAt.duration(to: .now).components
        emit?(.trace(.pendingCompleted, reason, Int(t.seconds * 1000 + t.attoseconds / 1_000_000_000_000_000)))
        self.submittedAt = nil
    }

    private func transfer(_ item: CBPeripheral, on manager: CBCentralManager) {
        guard manager === central, item === device, manager.state == .poweredOn,
              item.state == .connected, !cancelling, submitted || restoredConnection else {
            emit?(.trace(.ignoredCallback, .staleOwner, item.state.rawValue))
            return
        }
        logElapsed(nil)
        if let request, request.delay(at: .now) > 0 {
            guard !deferredEarlyConnection else { fail(.prematureConnection); return }
            deferredEarlyConnection = true
            retire(item, on: manager)
            return
        }
        guard let request, item.identifier == request.adapter, let callback = emit else { fail(.invalidHandoff); return }
        let link = BLETransport(targetID: item.identifier)
        // The link can disappear between didConnect and the handoff.
        guard link.adoptConnectedPeripheral(item, central: manager) else { fail(.handoffLost); return }
        clear() // Do not cancel the transferred peripheral.
        callback(.connected(link))
    }
}

extension AdapterWait: @preconcurrency CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard central === self.central else { return }
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        for item in restored {
            if item.identifier == request?.adapter && device == nil {
                device = item
                restoredConnection = true
            } else {
                central.cancelPeripheralConnection(item)
            }
        }
        emit?(.restored)
        if central.state == .poweredOn { resolve(central) }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        emit?(.trace(.centralState, nil, central.state.rawValue))
        switch central.state {
        case .poweredOn: resolve(central)
        case .poweredOff, .resetting:
            usedDelayOption = false
            submitted = false
            device = nil
            restoredConnection = false
            submittedAt = nil
            cancelling = false
            resetChecks()
            if request != nil {
                emit?(.trace(.standbyRadioOff, central.state == .poweredOff ? .radioOff : .radioResetting, nil))
            }
        case .unsupported: fail(.radioUnsupported)
        case .unauthorized: fail(.radioUnauthorized)
        case .unknown: emit?(.trace(.centralState, .radioUnknown, nil))
        @unknown default: fail(.peripheralStateUnknown)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        transfer(peripheral, on: central)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect item: CBPeripheral, error: Error?) {
        finished(central, item: item, error: error, reason: .connectFailed)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral item: CBPeripheral, error: Error?) {
        finished(central, item: item, error: error, reason: .pendingDisconnected)
    }

    private func finished(_ central: CBCentralManager, item: CBPeripheral, error: Error?,
                          reason: CarPlayDiagnosticJournal.Reason) {
        guard central === self.central, item === device, central.state == .poweredOn,
              item.state == .disconnected else {
            emit?(.trace(.ignoredCallback, reason, item.state.rawValue))
            return
        }
        if cancelling || !submitted {
            retired()
            resolve(central)
        } else {
            logElapsed(reason)
            if let error = error as NSError? {
                let domain: CarPlayDiagnosticJournal.Reason = switch error.domain {
                case CBErrorDomain: .coreBluetooth
                case CBATTErrorDomain: .attError
                default: .otherDomain
                }
                emit?(.trace(.pendingError, domain, error.code))
                if reason == .connectFailed, domain == .coreBluetooth,
                   error.code == CBError.Code.invalidParameters.rawValue,
                   usedDelayOption, !delayRejected, let request {
                    submitted = false
                    usedDelayOption = false
                    delayRejected = true
                    emit?(.trace(.pendingDelayFallback, .invalidParameters, Int(request.delay(at: .now).rounded(.up))))
                    resolve(central)
                    return
                }
            }
            fail(reason, (error as NSError?)?.code)
        }
    }
}
