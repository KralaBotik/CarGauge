import CarGaugeCore
import Combine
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

/// This laboratory path captures a single real wake and engine observation.
/// It never writes trips, requests an Activity or scans for peripherals.
@MainActor final class AutonomousStartProbe: NSObject, ObservableObject {
    static let shared = AutonomousStartProbe()
    private static let identifier = "CarGauge.autonomous-probe.v1"
    private static let consentKey = "carGauge.autonomous-probe-consent"
    private static let ticketFile = URL.applicationSupportDirectory
        .appending(path: "CarPlayAutonomy", directoryHint: .isDirectory)
        .appending(path: "Trial.json", directoryHint: .notDirectory)

    @Published var hasConsent = UserDefaults.standard.bool(forKey: consentKey) {
        didSet {
            guard oldValue != hasConsent else { return }
            UserDefaults.standard.set(hasConsent, forKey: Self.consentKey)
            if !hasConsent { cancel() }
        }
    }
    @Published private(set) var isEngaged = false
    @Published private(set) var status = "Испытание не подготовлено"
    private var ticket: AutonomousStartTicket?
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var previousState: CBManagerState?
    private var didSubmitConnection = false
    private var link: BLETransport?
    private var observation: Task<Void, Never>?
    private var deadline: Task<Void, Never>?

    private var verifiedID: UUID? { AdapterPreferences(defaults: .standard).verifiedID }

    func resumePendingAtLaunch() {
        guard central == nil, !isEngaged,
              let data = try? Data(contentsOf: Self.ticketFile),
              let saved = try? JSONDecoder().decode(AutonomousStartTicket.self, from: data) else { return }
        guard hasConsent, verifiedID == saved.adapter else {
            // Recover only to close the last OS operation after consent or the adapter changes.
            begin(saved.consuming(for: saved.adapter) ?? saved)
            return
        }
        begin(saved)
    }

    func arm() {
        guard hasConsent, !isEngaged, let verifiedID else { return }
        let ticket = AutonomousStartTicket(adapter: verifiedID)
        guard save(ticket) else {
            status = "Не удалось записать испытание"
            return
        }
        begin(ticket)
        record(.autonomyArmed, ticket: ticket)
    }

    private func begin(_ ticket: AutonomousStartTicket) {
        self.ticket = ticket
        isEngaged = true
        status = ticket.isConsumed ? "Закрываем прерванное испытание" : "Ожидаем сохранённый адаптер"
        previousState = nil
        didSubmitConnection = false
        central = CBCentralManager(delegate: self, queue: .main, options: [
            CBCentralManagerOptionRestoreIdentifierKey: Self.identifier,
            CBCentralManagerOptionShowPowerAlertKey: false
        ])
    }

    func cancel() {
        guard let ticket else { return }
        record(.autonomyCancelled, ticket: ticket, reason: .manual)
        finish("Испытание остановлено")
    }

    private func finish(_ message: String) {
        ticket = nil
        observation?.cancel()
        deadline?.cancel()
        observation = nil
        deadline = nil
        if let link {
            link.disconnect()
        } else if let central, let peripheral {
            central.cancelPeripheralConnection(peripheral)
        }
        central?.delegate = nil
        peripheral = nil
        central = nil
        link = nil
        try? FileManager.default.removeItem(at: Self.ticketFile)
        isEngaged = false
        status = message
    }

    private func resolve(_ manager: CBCentralManager) {
        guard let ticket, manager.state == .poweredOn, link == nil else { return }
        let cached = peripheral ?? manager.retrievePeripherals(withIdentifiers: [ticket.adapter]).first
        if ticket.isConsumed || !hasConsent || verifiedID != ticket.adapter {
            peripheral = cached
            record(.autonomyCancelled, ticket: ticket, reason: .interrupted)
            finish("Прерванное испытание закрыто")
            return
        }
        guard let known = cached else {
            record(.autonomyInconclusive, ticket: ticket, reason: .noData)
            finish("В кеше Bluetooth нет адаптера. Подключите его вручную перед испытанием.")
            return
        }
        peripheral = known
        switch known.state {
        case .connected: observe(known, on: manager)
        case .connecting: didSubmitConnection = true
        case .disconnected:
            guard !didSubmitConnection else { return }
            didSubmitConnection = true
            manager.connect(known, options: [
                CBConnectPeripheralOptionStartDelayKey: NSNumber(value: AutonomousStartProbePolicy.initialConnectDelay)
            ])
        case .disconnecting:
            record(.autonomyInconclusive, ticket: ticket, reason: .transport)
            finish("Bluetooth завершает старое соединение. Повторите испытание после отключения.")
        @unknown default:
            finish("Состояние BLE неизвестно")
        }
    }

    private func observe(_ device: CBPeripheral, on manager: CBCentralManager) {
        guard let ticket, observation == nil, manager.state == .poweredOn,
              AutonomousStartProbePolicy.matches(armed: ticket.adapter, verified: verifiedID,
                                                 observed: device.identifier) else { return }
        // Unarm before I/O, including across crashes and system process eviction.
        guard let consumed = ticket.consuming(for: device.identifier), save(consumed) else {
            record(.autonomyInconclusive, ticket: ticket, reason: .interrupted)
            finish("Не удалось зафиксировать завершение ожидания")
            return
        }
        self.ticket = consumed
        let transport = BLETransport(targetID: ticket.adapter)
        guard transport.adoptConnectedPeripheral(device, central: manager) else {
            record(.autonomyInconclusive, ticket: ticket, reason: .transport)
            finish("BLE восстановлен, соединение уже недоступно")
            return
        }
        link = transport
        status = "BLE доступен, проверяем ЭБУ"
        record(.autonomyAdapterConnected, ticket: ticket)
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(AutonomousStartProbePolicy.observationLimit)) } catch { return }
            guard let self, self.ticket?.session == ticket.session else { return }
            self.record(.autonomyInconclusive, ticket: ticket, reason: .timeout)
            self.finish("ЭБУ не ответил в отведённое время")
        }
        observation = Task { [weak self] in
            let client = ELM327Client(transport: transport)
            do {
                try await transport.connect()
                try await client.initialize()
                let coolant = try await client.readCoolant()
                let snapshot = try await client.readSupplementary(source: .vehicle, coolant: coolant,
                                                                   includeVoltage: false)
                guard let self, self.ticket?.session == ticket.session, !Task.isCancelled else { return }
                let rpm = snapshot.rpm.flatMap { reading in
                    client.latestDriveReadings[.rpm]?.quality == .received ? reading : nil
                }
                let result = client.latestDriveReadings[.coolant]?.quality == .received
                    ? AutonomousStartProbePolicy.classify(coolant: coolant, rpm: rpm, at: .now)
                    : .insufficient
                switch result {
                case .running:
                    self.record(.autonomyEngineObserved, ticket: ticket, sampleDate: coolant.timestamp)
                    self.record(.autonomyActivityNeedsUserAction, ticket: ticket)
                    self.finish("Получены температура и обороты. Для карточки используйте кнопку «Запустить приборы».")
                case .stopped:
                    self.record(.autonomyEngineStopped, ticket: ticket, sampleDate: coolant.timestamp)
                    self.finish("ЭБУ ответил, обороты нулевые. Испытание остановлено.")
                case .insufficient:
                    self.record(.autonomyInconclusive, ticket: ticket, reason: .noData)
                    self.finish("Свежих однозначных показаний для вывода о двигателе недостаточно")
                }
            } catch {
                guard let self, self.ticket?.session == ticket.session, !Task.isCancelled else { return }
                self.record(.autonomyInconclusive, ticket: ticket, command: client.lastCommand,
                            reason: (error as? OBDError == .timeout || error is SupplementaryTimeout) ? .timeout : .transport)
                self.finish("Связь прервалась до подтверждения показаний")
            }
        }
    }

    private func save(_ ticket: AutonomousStartTicket) -> Bool {
        do {
            var directory = Self.ticketFile.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            try JSONEncoder().encode(ticket)
                .write(to: Self.ticketFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            return false
        }
    }

    private func record(_ kind: CarPlayDiagnosticJournal.Kind, ticket: AutonomousStartTicket, command: String? = nil,
                        reason: CarPlayDiagnosticJournal.Reason? = nil, sampleDate: Date? = nil) {
        let at = Date()
        Task {
            let journal = CarPlayRuntimeJournal.journal
            await journal.record(kind, session: ticket.session, at: at, command: command, reason: reason,
                                 sampleDate: sampleDate, source: .vehicle)
            try? await journal.flush()
        }
    }
}

extension AutonomousStartProbe: @preconcurrency CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard central === self.central, let ticket else { return }
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        central.stopScan()
        peripheral = restored.first {
            AutonomousStartProbePolicy.matches(armed: ticket.adapter, verified: verifiedID, observed: $0.identifier)
        }
        for item in restored where item !== peripheral { central.cancelPeripheralConnection(item) }
        guard peripheral != nil else { return }
        record(.autonomyRestored, ticket: ticket)
        // The radio state callback may follow restoration.
        if central.state == .poweredOn { resolve(central) }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central, let ticket, link == nil, previousState != central.state else { return }
        previousState = central.state
        switch central.state {
        case .poweredOn:
            resolve(central)
        case .poweredOff, .unauthorized, .unsupported:
            record(.autonomyInconclusive, ticket: ticket, reason: .bluetoothUnavailable)
            finish("Bluetooth недоступен. Включите его и подготовьте новое испытание.")
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === self.central, peripheral === self.peripheral else { return }
        observe(peripheral, on: central)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard central === self.central, peripheral === self.peripheral, let ticket else { return }
        record(.autonomyInconclusive, ticket: ticket, reason: .transport)
        finish("Соединение с адаптером не установлено")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard central === self.central, peripheral === self.peripheral, let ticket else { return }
        record(.autonomyInconclusive, ticket: ticket, reason: .transport)
        finish("Адаптер отключился до измерения")
    }
}
