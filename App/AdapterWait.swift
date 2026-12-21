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
        case restored, waiting, radioOff, unavailable, failed(Int?), connected(BLETransport)
    }

    private var central: CBCentralManager?
    private var device: CBPeripheral?
    private var request: AdapterStandby?
    private var submitted = false
    private var supersedeDelay = false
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
    func expedite(_ plan: AdapterStandby) {
        guard plan.adapter == request?.adapter, plan.phase == .waiting,
              let central else { return }
        request = plan
        supersedeDelay = true
        if central.state == .poweredOn { resolve(central) }
    }

    func cancel() {
        if let device, let central, central.state == .poweredOn {
            central.cancelPeripheralConnection(device)
        }
        central?.delegate = nil
        clear()
    }

    private func clear() {
        request = nil
        supersedeDelay = false
        emit = nil
        central = nil
        device = nil
        submitted = false
        deferredEarlyConnection = false
    }

    private func fail(_ event: Event = .unavailable) {
        let callback = emit
        let notify = request != nil
        cancel()
        if notify { callback?(event) }
    }

    private func resolve(_ manager: CBCentralManager) {
        guard manager === central, manager.state == .poweredOn else { return }
        if retiringTrial {
            retiringTrial = false
            // Retire just the obsolete connection request, not the journal.
            try? FileManager.default.removeItem(at: trial)
        }
        guard let request else { cancel(); return }
        guard let known = device ?? manager.retrievePeripherals(withIdentifiers: [request.adapter]).first else {
            fail()
            return
        }
        device = known
        if supersedeDelay {
            supersedeDelay = false
            if known.state == .connecting || (submitted && known.state == .disconnected) {
                manager.cancelPeripheralConnection(known)
                submitted = true
                manager.connect(known, options: nil)
                emit?(.waiting)
                return
            }
        }
        switch known.state {
        case .connected: transfer(known, on: manager)
        case .connecting:
            if !submitted { emit?(.waiting) }
            submitted = true
        case .disconnecting, .disconnected:
            guard !submitted else { return }
            submitted = true
            let delay = request.delay(at: .now)
            let options: [String: Any]? = delay > 0
                ? [CBConnectPeripheralOptionStartDelayKey: NSNumber(value: delay.rounded(.up))] : nil
            manager.connect(known, options: options)
            emit?(.waiting)
        @unknown default: fail()
        }
    }

    private func transfer(_ item: CBPeripheral, on manager: CBCentralManager) {
        guard manager === central, item === device else { return }
        if let request, request.delay(at: .now) > 0 {
            guard !deferredEarlyConnection else { fail(); return }
            deferredEarlyConnection = true
            submitted = false
            manager.cancelPeripheralConnection(item)
            return
        }
        guard let request, item.identifier == request.adapter, let callback = emit else { fail(); return }
        let link = BLETransport(targetID: item.identifier)
        // The link can disappear between didConnect and the handoff.
        guard link.adoptConnectedPeripheral(item, central: manager) else { fail(.failed(nil)); return }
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
            } else {
                central.cancelPeripheralConnection(item)
            }
        }
        emit?(.restored)
        if central.state == .poweredOn { resolve(central) }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        switch central.state {
        case .poweredOn: resolve(central)
        case .poweredOff, .resetting:
            submitted = false
            device = nil
            if request != nil { emit?(.radioOff) }
        case .unsupported, .unauthorized: fail()
        default: break
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        transfer(peripheral, on: central)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect item: CBPeripheral, error: Error?) {
        guard central === self.central, item === device else { return }
        // A superseded delayed request can finish after its replacement.
        guard item.state != .connecting, item.state != .connected else { return }
        fail(.failed((error as NSError?)?.code))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral item: CBPeripheral, error: Error?) {
        guard central === self.central, item === device, central.state == .poweredOn else { return }
        // The retiring connection can deliver didDisconnect after the
        // new delayed connect was submitted. Do not retry a live request.
        if !submitted { resolve(central) }
        else if item.state != .connecting { fail(.failed((error as NSError?)?.code)) }
    }
}
