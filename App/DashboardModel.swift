import CarGaugeCore
import Combine
import Foundation
import UserNotifications

enum MeasurementPhase: Hashable {
    case idle, awaitingAdapter, connecting, streaming, retrying, failed, stopped, parked
}

@MainActor final class DashboardModel: ObservableObject {
    @Published private(set) var coolant: Reading?
    @Published private(set) var coolantSourceAmbiguous = false
    @Published private(set) var supplementary: TelemetrySnapshot?
    @Published private(set) var history: [WarmupHistory.Point] = []
    private(set) var tripStartedAt: Date?
    @Published private(set) var level: ThermalLevel = .normal
    @Published private(set) var phase: MeasurementPhase = .idle
    @Published private(set) var thresholds: ThermalThresholds
    @Published private(set) var status = "Ожидание запуска"
    @Published private(set) var isRunning = false
    @Published private(set) var ble: BLETransport
    @Published private(set) var discoveryBLE = BLETransport()
    @Published private(set) var adapterSetupMessage: String?
    @Published private(set) var completedAdapterSelection: UUID?
    @Published private(set) var activityIsRunning = false
    @Published var presentationMessage: String?
    @Published private(set) var notificationMessage: String?
    @Published var autoConnect = UserDefaults.standard.object(forKey: "autoConnect") == nil
        || UserDefaults.standard.bool(forKey: "autoConnect") {
        didSet { UserDefaults.standard.set(autoConnect, forKey: "autoConnect") }
    }
    #if !CARGAUGE_BASIC
    @Published var autoLiveActivity = UserDefaults.standard.bool(forKey: "autoLiveActivity") {
        didSet {
            UserDefaults.standard.set(autoLiveActivity, forKey: "autoLiveActivity")
            if !autoLiveActivity && activityWasAutomatic { endActivity() }
            if autoLiveActivity {
                manuallyEndedActivity = false
                attemptedAutoActivity = false
                startAutomaticActivityIfPossible()
            }
        }
    }
    var widgetContainerAvailable: Bool { presentation.groupIsAvailable }
    #endif
    @Published private(set) var diagnosticReport: DiagnosticReport?
    @Published private(set) var diagnosticStorageMessage: String?
    private let diagnosticStore = DiagnosticLocalStore(
        directory: URL.applicationSupportDirectory.appending(path: "VehicleDiagnostics", directoryHint: .isDirectory))
    private var backupRestoreInProgress = false
    private var lastSurveyCheckpoint: ContinuousClock.Instant?
    private var survey: DiagnosticSurvey?
    private var surveyOwner: UUID?
    private var surveyDeadline: ContinuousClock.Instant?
    private var firstObservedOnLink: Date?
    private var adapterIdentification: String?
    #if DEBUG
    private var diagnosticFixture: Bool {
        ProcessInfo.processInfo.arguments.contains("--diagnostic-survey-fixture")
    }
    #endif
    var canSurvey: Bool {
        guard phase == .streaming, sceneIsActive, survey == nil, !isAdapterSetupOpen else { return false }
        #if DEBUG
        if source == .simulator { return diagnosticFixture }
        #endif
        return source == .vehicle && hasConfiguredAdapter
    }
    var surveyIsRunning: Bool { diagnosticReport?.state == .running && survey != nil }
    var surveyAllowsExport: Bool { survey == nil }

    @Published private(set) var adapterStage = "Ожидание"
    @Published private var supportResponses: [OBDSupportPage: String] = [:]
    var pidSupportSummary: String {
        OBDSupportPage.allCases.map { page in
            "\(page.rawValue): \(supportResponses[page] ?? "ещё не проверено")"
        }.joined(separator: " · ")
    }
    @Published private(set) var configuredName: String?
    @Published private(set) var hasConfiguredAdapter: Bool
    private var pendingAdapterID: UUID?
    private var pendingAdapterName: String?
    private var isAdapterSetupOpen = false
    private var resumeAfterAdapterSetup = false

    var source: DataSource {
        #if DEBUG
        if launchScenario != nil || previewUsesSamples { return .simulator }
        #endif
        return .vehicle
    }

    @Published private(set) var awaitingECU = false

    var connectionTitle: String {
        if phase == .failed {
            switch ble.diagnosticDetail {
            case .poweredOff: return "Bluetooth выключен"
            case .unauthorized: return "Нет доступа к Bluetooth"
            case .unavailable: return "Bluetooth недоступен"
            case .unsupportedProfile: return "Адаптер не поддерживается"
            default: break
            }
        }
        switch phase {
        case .awaitingAdapter: return "Адаптер не настроен"
        case .connecting: return awaitingECU ? "Ожидание ответа ЭБУ" : "Подключение к адаптеру…"
        case .streaming: return "Подключено"
        case .retrying: return "Восстанавливаем связь…"
        case .failed: return "Нет связи с автомобилем"
        case .stopped: return "Измерения остановлены"
        case .parked: return "Ожидание поездки"
        case .idle: return canRetryConnection ? "Готово к подключению" : "Адаптер не настроен"
        }
    }
    var canRetryConnection: Bool { adapterPreferences.preferredID != nil || source == .simulator }
    var isCheckingSelection: Bool { pendingAdapterID != nil && isRunning }

    let drive = DriveMonitor()
    private let presentation = TelemetryPresentation()
    private let adapterPreferences: AdapterPreferences
    #if DEBUG
    private let launchScenario: SimulationScenario?
    let discoveryFixture: Bool
    private let waitingFixture: Bool
    private var previewUsesSamples = false
    #endif
    private var session: Task<Void, Never>?
    private var transport: (any OBDTransport)?
    private var supplementaryRecovery = SupplementaryRecovery()
    private var runID = UUID()
    private var monitor = OverheatMonitor()
    private var warmup = WarmupHistory()
    private var started = false
    private var sceneIsActive = false
    private var backgroundSince: ContinuousClock.Instant?
    private var manuallyStopped = false
    private var attemptedAutoActivity = false
    private var manuallyEndedActivity = false
    private var activityWasAutomatic = false
    private var allowsNotifications = false
    private static let thresholdsKey = "thermalThresholds"

    init() {
        let preferences = AdapterPreferences(defaults: .standard)
        adapterPreferences = preferences
        configuredName = preferences.name
        hasConfiguredAdapter = preferences.verifiedID != nil
        ble = BLETransport(targetID: preferences.preferredID)
        phase = preferences.preferredID == nil ? .awaitingAdapter : .idle
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        launchScenario = args.firstIndex(of: "--simulation-scenario").flatMap { index in
            args.indices.contains(index + 1) ? SimulationScenario(rawValue: args[index + 1]) : nil
        } ?? (args.contains("--diagnostic-survey-fixture") || args.contains("--telemetry-history-fixture") ? .warmup : nil)
        discoveryFixture = args.contains("--adapter-list-fixture")
        waitingFixture = args.contains("--adapter-waiting-fixture")
        if launchScenario != nil { hasConfiguredAdapter = true }
        #endif
        let saved = UserDefaults.standard.data(forKey: Self.thresholdsKey)
            .flatMap { try? JSONDecoder().decode(ThermalThresholds.self, from: $0) }
        thresholds = saved ?? .standard
        monitor.apply(thresholds)
        if source == .vehicle {
            Task { [weak self] in
                guard let self else { return }
                do { try await ensurePersistedPreviousSurveys() }
                catch { diagnosticStorageMessage = error.localizedDescription }
                let latest = try? await drive.archive.lastManualSurvey()
                if survey == nil && diagnosticReport == nil { diagnosticReport = latest }
            }
        }
        observeRadioPower()
    }

    func sceneChanged(active: Bool, background: Bool) {
        let becameActive = active && !sceneIsActive
        let returningFromBackground = active && backgroundSince != nil
        let expiredInBackground = active && backgroundBudgetExpired
        if background, backgroundSince == nil { backgroundSince = .now }
        if active { backgroundSince = nil }
        sceneIsActive = active
        presentation.isForeground = active
        ble.allowsUnfilteredScan = active
        if !active { finishSurvey("Приложение перестало быть активным") }
        if background {
            discoveryBLE.cancelDiscovery()
            if source == .vehicle, isRunning, phase == .connecting || phase == .retrying {
                if pendingAdapterID != nil {
                    pendingAdapterID = nil
                    pendingAdapterName = nil
                    adapterSetupMessage = "Проверка прервана. Обновите список и выберите адаптер снова."
                }
                pauseSession("Подключение приостановлено")
            }
        }

        if !started {
            guard active else { return }
            started = true
            presentation.cleanUpPreviousRun()
            #if DEBUG
            if waitingFixture {
                hasConfiguredAdapter = true
                phase = .connecting
                awaitingECU = true
                adapterStage = "Проверка ELM327 и ЭБУ"
                isRunning = true
                return
            }
            #endif
            if source == .simulator || (autoConnect && adapterPreferences.preferredID != nil) { start() }
            Task { await refreshNotificationPermission() }
            return
        }

        guard becameActive else { return }
        refreshActivityState()
        Task { await refreshNotificationPermission() }
        if expiredInBackground && source == .vehicle && isRunning && !isCheckingSelection {
            pauseSession("Измерения в фоне приостановлены")
        }
        let sessionNeedsRecovery = !isRunning || (phase == .streaming && coolant?.isFresh(at: Date()) != true)
        if source == .vehicle, adapterPreferences.preferredID != nil, !isAdapterSetupOpen,
           autoConnect, !manuallyStopped, sessionNeedsRecovery, (phase != .parked || returningFromBackground) {
            start(preservingHistory: true)
        } else {
            startAutomaticActivityIfPossible()
        }
    }

    func startDiagnosticSurvey() {
        guard canSurvey else { return }
        let candidate = DiagnosticSurvey(firstObservedCoolantAt: firstObservedOnLink,
                                         adapterName: configuredName ?? ble.connectedName,
                                         adapterIdentification: adapterIdentification, source: source,
                                         stationaryConfirmedByUser: true, profile: drive.confirmedVehicleProfile)
        surveyOwner = runID
        lastSurveyCheckpoint = nil
        surveyDeadline = .now.advanced(by: .seconds(180))
        survey = candidate
        publishSurvey(candidate)
    }

    func cancelDiagnosticSurvey() { finishSurvey("Остановлено пользователем") }

    private func finishSurvey(_ reason: String) {
        guard let survey else { return }
        survey.interrupt(reason)
        publishSurvey(survey)
    }

    func ensurePersistedPreviousSurveys() async throws {
        try await diagnosticStore.reconcile(into: drive.archive)
    }

    func createBackup(at destination: URL) async throws {
        try await diagnosticStore.createBackup(in: drive.archive, at: destination,
                                               preferences: .init(defaults: .standard))
    }

    func installBackup(_ backup: StagedVehicleBackup) async throws -> URL? {
        guard !isRunning, !backupRestoreInProgress else { throw VehicleBackupError.activeSession }
        backupRestoreInProgress = true
        do {
            try await ensurePersistedPreviousSurveys()
            return try await drive.archive.installVehicleBackup(backup, retaining: .init(defaults: .standard))
        } catch {
            backupRestoreInProgress = false
            throw error
        }
    }

    private func publishSurvey(_ work: DiagnosticSurvey) {
        guard survey === work || diagnosticReport?.id == work.report.id else { return }
        let report = work.report
        diagnosticReport = report
        guard report.source == "vehicle" else {
            if report.state != .running, !work.isExecuting, survey === work {
                survey = nil
                surveyOwner = nil
                surveyDeadline = nil
            }
            return
        }
        if report.state != .running, !work.isExecuting, survey === work {
            survey = nil
            let owner = surveyOwner
            surveyOwner = nil
            surveyDeadline = nil
            Task {
                do {
                    // Leave a recovery copy until the receipt is known durable.
                    try await diagnosticStore.save(report)
                } catch {
                    if diagnosticReport?.id == report.id { diagnosticStorageMessage = error.localizedDescription }
                }
                let archived = await drive.saveManual(report, owner: owner)
                if archived { try? await diagnosticStore.markImported(report.id) }
                guard diagnosticReport?.id == report.id else { return }
                diagnosticStorageMessage = archived ? nil : "Отчёт пока не попал в историю. Доступен экспорт."
            }
        } else if report.state == .running,
                  lastSurveyCheckpoint.map({ $0.duration(to: .now) >= .seconds(5) }) ?? true {
            lastSurveyCheckpoint = .now
            Task {
                do { try await diagnosticStore.save(report) }
                catch {
                    if diagnosticReport?.id == report.id { diagnosticStorageMessage = error.localizedDescription }
                }
            }
        }
    }

    func setThreshold(_ limit: ThermalThresholds.Limit, to value: Int) {
        guard let adjusted = thresholds.setting(limit, to: value) else { return }
        applyThresholds(adjusted)
    }

    func resetThresholds() { applyThresholds(.standard) }

    private func applyThresholds(_ values: ThermalThresholds) {
        thresholds = values
        UserDefaults.standard.set(try? JSONEncoder().encode(values), forKey: Self.thresholdsKey)
        monitor.apply(values)
        level = monitor.update(coolant, at: Date())
    }

    func selectDevice(_ id: UUID) {
        guard isAdapterSetupOpen, !isCheckingSelection, discoveryBLE.select(id) else { return }
        resumeAfterAdapterSetup = isRunning || resumeAfterAdapterSetup
        pendingAdapterID = id
        pendingAdapterName = discoveryBLE.connectedName
        adapterSetupMessage = nil
        ble = discoveryBLE
        ble.allowsUnfilteredScan = sceneIsActive
        observeRadioPower()
        discoveryBLE = BLETransport()
        start(preservingHistory: true)
    }

    func openAdapterSetup() {
        guard !isAdapterSetupOpen else { return }
        isAdapterSetupOpen = true
        adapterSetupMessage = nil
        discoverAdapters()
    }

    func discoverAdapters(extended: Bool = false) {
        guard isAdapterSetupOpen, sceneIsActive, !isCheckingSelection else { return }
        #if DEBUG
        if discoveryFixture { return }
        #endif
        guard source == .vehicle else { return }
        adapterSetupMessage = nil
        discoveryBLE.discover(extended: extended)
    }

    func leaveAdapterSetup() {
        guard isAdapterSetupOpen else { return }
        isAdapterSetupOpen = false
        discoveryBLE.cancelDiscovery()
        if isCheckingSelection { stop() }
        let resume = resumeAfterAdapterSetup
        resumeAfterAdapterSetup = false
        if resume, !isRunning, sceneIsActive, adapterPreferences.preferredID != nil {
            start(preservingHistory: true)
        }
    }

    func resetAdapter() {
        pendingAdapterID = nil
        pendingAdapterName = nil
        adapterPreferences.clear()
        stop()
        resetHistory()
        hasConfiguredAdapter = false
        configuredName = nil
        phase = .awaitingAdapter
        supportResponses = [:]
        status = "Выберите новый адаптер"
    }

    func start(preservingHistory: Bool = false) {
        guard !backupRestoreInProgress else { return }
        let previousLevel = level
        let previousMonitor = monitor
        let targetID = pendingAdapterID ?? adapterPreferences.preferredID
        if !preservingHistory || pendingAdapterID != nil { supplementaryRecovery = SupplementaryRecovery() }
        stopSession(resetBLE: false)
        manuallyStopped = false
        supportResponses = [:]
        attemptedAutoActivity = false
        if !preservingHistory { manuallyEndedActivity = false }
        guard source == .simulator || targetID != nil else {
            phase = .awaitingAdapter
            status = "Сначала выберите BLE-адаптер"
            return
        }
        if preservingHistory {
            warmup.interrupt()
            level = previousLevel
            monitor = previousMonitor
        } else {
            resetHistory()
        }
        if source == .vehicle && (ble.isClosed || ble.selectedID != targetID) { replaceBLE() }
        let id = runID
        isRunning = true
        awaitingECU = false
        phase = .connecting
        status = "Подключение…"

        session = Task { [weak self] in
            await self?.run(id: id, targetID: targetID)
        }
    }

    func stop() {
        manuallyStopped = true
        pendingAdapterID = nil
        pendingAdapterName = nil
        stopSession()
    }

    private func replaceBLE() {
        let replacement = BLETransport(targetID: pendingAdapterID ?? adapterPreferences.preferredID)
        replacement.allowsUnfilteredScan = sceneIsActive
        ble = replacement
        observeRadioPower()
    }

    private func observeRadioPower() {
        let observedLink = ble
        observedLink.radioDidPowerOn = { [weak self, weak observedLink] in
            guard let self, let observedLink, ble === observedLink else { return }
            recoverAfterRadioPowerOn()
        }
    }

    private func recoverAfterRadioPowerOn() {
        guard phase == .failed, !isRunning, sceneIsActive, autoConnect, !manuallyStopped,
              !isAdapterSetupOpen, source == .vehicle, adapterPreferences.preferredID != nil,
              ble.diagnosticDetail == .poweredOff, ble.radioIsPoweredOn else { return }
        start(preservingHistory: true)
    }

    private func stopSession(resetBLE: Bool = true, engineStopped: Bool = false) {
        if source == .vehicle || drive.isFixture {
            let old = runID
            let reason = engineStopped ? "engine_stopped" : "measurement_stopped"
            Task { await drive.lose(owner: old, reason: reason) }
        }
        finishSurvey("Сеанс измерений завершён")
        firstObservedOnLink = nil
        runID = UUID()
        session?.cancel()
        session = nil
        transport?.disconnect()
        transport = nil
        if resetBLE {
            ble.disconnect()
            replaceBLE()
        }
        isRunning = false
        phase = .stopped
        status = "Измерение остановлено"
        adapterStage = "Ожидание"
        coolant = nil
        supplementary = nil
        monitor = OverheatMonitor()
        monitor.apply(thresholds)
        level = .normal
        presentation.clearWidget()
        endActivity()
    }

    private func resetHistory() {
        warmup = WarmupHistory()
        tripStartedAt = nil
        history = []
    }

    func toggleActivity() {
        attemptedAutoActivity = true
        if presentation.hasActivity {
            manuallyEndedActivity = true
            endActivity()
            return
        }
        startActivity(automatically: false)
    }

    private func startAutomaticActivityIfPossible() {
        #if !CARGAUGE_BASIC
        guard autoLiveActivity, !attemptedAutoActivity, !manuallyEndedActivity, sceneIsActive,
              !presentation.hasActivity, coolant?.isFresh(at: Date()) == true else { return }
        attemptedAutoActivity = true
        startActivity(automatically: true)
        #endif
    }

    private func startActivity(automatically: Bool) {
        guard sceneIsActive, coolant != nil else { return }
        let id = runID
        do {
            try presentation.startActivity(source: source) { [weak self] in
                guard let self, self.runID == id, let coolant = self.coolant else { return nil }
                return (coolant, self.level)
            } onDeferredResult: { [weak self] error in
                guard let self, self.runID == id else { return }
                self.refreshActivityState()
                if let error { self.handleActivityStartFailure(error, automatic: automatically) }
            }
            activityWasAutomatic = automatically
            activityIsRunning = presentation.hasActivity
            presentationMessage = nil
        } catch {
            handleActivityStartFailure(error, automatic: automatically)
        }
    }

    private func handleActivityStartFailure(_ error: any Error, automatic: Bool) {
        activityWasAutomatic = false
        if automatic && TelemetryPresentation.isRetryableStartError(error) {
            attemptedAutoActivity = false
        } else {
            presentationMessage = error.localizedDescription
        }
    }

    func refreshActivityState() {
        let running = presentation.hasActivity
        if activityIsRunning != running { activityIsRunning = running }
    }

    func requestWarningNotifications() async {
        do {
            allowsNotifications = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            notificationMessage = allowsNotifications ? "Уведомления разрешены" : "Уведомления выключены в настройках iPhone"
        } catch {
            notificationMessage = error.localizedDescription
        }
    }

    private func refreshNotificationPermission() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        allowsNotifications = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
    }

    private func endActivity() {
        presentation.endActivity()
        activityIsRunning = false
        activityWasAutomatic = false
    }

    private func run(id: UUID, targetID: UUID?) async {
        var retryBudget = VehicleRetryBudget()
        let source = source
        let recordsDrive = source == .vehicle || drive.isFixture
        let startedAt = ContinuousClock.now
        var engine = EngineIdleMonitor()
        var lastCapturedCoolant: Date?
        var rpmRetryAt: ContinuousClock.Instant? =
            supplementaryRecovery.skippedSensors.contains(.rpm) ? .now.advanced(by: .seconds(30)) : nil
        #if DEBUG
        var simulatedBreak = launchScenario == .reconnect
        var engineFixtureTime = Date(timeIntervalSinceReferenceDate: 0)
        #endif
        while !Task.isCancelled && id == runID {
            let link: any OBDTransport
            #if DEBUG
            if let scenario = launchScenario {
                let selected: SimulationScenario = scenario == .reconnect
                    ? (simulatedBreak ? .disconnect : .warmup) : scenario
                link = SimulatedTransport(scenario: selected, telemetryProfile: drive.isFixture)
            } else {
                link = ble
            }
            #else
            link = ble
            #endif
            transport = link
            let client = ELM327Client(transport: link)
            do {
                awaitingECU = false
                phase = .connecting
                status = "Подключение…"
                adapterStage = "Связь по Bluetooth"
                try await link.connect()
                guard !Task.isCancelled, id == runID else { return }
                let connectedAt = Date()
                awaitingECU = true
                adapterStage = "Проверка ELM327 и ЭБУ"
                try await client.initialize(voltageSource: supplementaryRecovery.initialVoltageSource)
                guard !Task.isCancelled, id == runID else { return }
                adapterIdentification = client.adapterIdentification
                firstObservedOnLink = nil
                lastCapturedCoolant = nil
                if recordsDrive {
                    drive.didConnect(owner: id, at: connectedAt, adapterID: targetID)
                    guard !Task.isCancelled, id == runID else { return }
                }
                while !Task.isCancelled && id == runID {
                    if source == .vehicle, startedAt.duration(to: .now) >= .seconds(VehicleSessionPolicy.maximumSessionTime) {
                        pauseSession("Длительный сеанс завершён")
                        return
                    }
                    if source == .vehicle, backgroundBudgetExpired {
                        pauseSession("Измерения в фоне приостановлены")
                        return
                    }
                    let cycleStartedAt = DriveClock.now
                    let regularPeriod = drive.pollPeriod(inBackground: backgroundSince != nil)
                    let nextCoolantAt = cycleStartedAt + regularPeriod
                    let reading = try await client.readCoolant()
                    guard !Task.isCancelled, id == runID else { return }
                    let receivedAt = Date()
                    guard reading.isFresh(at: receivedAt) else { throw OBDError.noData }
                    if firstObservedOnLink == nil { firstObservedOnLink = receivedAt }
                    let selectedNewAdapter = pendingAdapterID != nil
                    if let targetID, source == .vehicle {
                        let changedAdapter = adapterPreferences.verifiedID != targetID
                        let name = pendingAdapterName ?? ble.connectedName
                        if changedAdapter || selectedNewAdapter || (configuredName == nil && name != nil) {
                            guard adapterPreferences.confirm(id: targetID, name: name,
                                                             coolant: reading, at: receivedAt) else { throw OBDError.noData }
                            if selectedNewAdapter && changedAdapter {
                                resetHistory()
                                monitor = OverheatMonitor()
                                monitor.apply(thresholds)
                            }
                            configuredName = adapterPreferences.name
                            hasConfiguredAdapter = true
                        }
                    }
                    pendingAdapterID = nil
                    pendingAdapterName = nil
                    awaitingECU = false
                    phase = .streaming
                    if selectedNewAdapter { completedAdapterSelection = UUID() }
                    adapterStage = "ELM327 и ЭБУ отвечают"
                    status = "Получены данные температуры"
                    coolantSourceAmbiguous = client.latestDriveReadings[.coolant]?.quality == .ambiguous
                    accept(reading, source: source)
                    startAutomaticActivityIfPossible()
                    presentation.publish(coolant: reading, source: source, level: level)
                    refreshActivityState()
                    if recordsDrive {
                        drive.observeCoolant(owner: id, reading: client.latestDriveReadings[.coolant], thresholds: thresholds)
                    }
                    if let retryAt = rpmRetryAt, ContinuousClock.now >= retryAt {
                        supplementaryRecovery.allowRPMRetry()
                        rpmRetryAt = nil
                    }
                    let readVoltage = !recordsDrive || drive.shouldReadVoltage(at: DriveClock.now)
                    var snapshot = try await client.readSupplementary(source: source, coolant: reading,
                        skipping: supplementaryRecovery.skippedSensors, includeVoltage: readVoltage,
                        nextCoolantAt: recordsDrive ? nextCoolantAt : nil)
                    guard !Task.isCancelled, id == runID else { return }
                    if (!readVoltage || client.voltageDeferredForCoolant), let previous = supplementary, previous.voltage?.isFresh(at: .now) == true {
                        snapshot.voltage = previous.voltage
                        snapshot.voltageSource = previous.voltageSource
                    }
                    supplementary = snapshot
                    drive.observePrimaryDuration(DriveClock.now - cycleStartedAt)
                    retryBudget.didCompleteCycle()
                    if recordsDrive {
                        lastCapturedCoolant = reading.timestamp
                        try await drive.capture(owner: id, client: client, background: !sceneIsActive, thermal: level,
                                                thresholds: thresholds, nextCoolantAt: nextCoolantAt - (survey == nil ? 0 : 0.24))
                        guard !Task.isCancelled, id == runID else { return }
                        supportResponses = drive.masks
                    }
                    let engineSample: (rpm: Reading?, at: Date)
                    let pollDelay: Duration
                    #if DEBUG
                    if diagnosticFixture {
                        engineSample = (snapshot.rpm, .now)
                        pollDelay = .milliseconds(120)
                    } else if launchScenario == .engineOff {
                        // XCTest can suspend the simulator between samples. Drive this fixture by sample count.
                        engineFixtureTime += 2
                        engineSample = (snapshot.rpm.map { Reading($0.value, at: engineFixtureTime) }, engineFixtureTime)
                        pollDelay = .milliseconds(150)
                    } else {
                        engineSample = (snapshot.rpm, .now)
                        pollDelay = .seconds(regularPeriod)
                    }
                    #else
                    engineSample = (snapshot.rpm, .now)
                    pollDelay = .seconds(regularPeriod)
                    #endif
                    if let surveyDeadline, ContinuousClock.now >= surveyDeadline {
                        finishSurvey("Истекло время обследования")
                    }
                    if source == .vehicle,
                       let speed = drive.readings[.speed],
                       speed.isFresh(at: DriveClock.now, within: 3), (speed.value ?? 0) > 0 {
                        finishSurvey("Обследование остановлено при движении")
                    }
                    let shouldPark = engine.shouldPark(after: engineSample.rpm, at: engineSample.at)
                    if shouldPark && survey == nil {
                        pauseSession("Обороты двигателя упали до нуля", engineStopped: true)
                        return
                    }
                    if sceneIsActive, let survey {
                        #if DEBUG
                        let budget = diagnosticFixture || drive.hasDiagnosticBudget(until: nextCoolantAt)
                        #else
                        let budget = drive.hasDiagnosticBudget(until: nextCoolantAt)
                        #endif
                        if budget {
                            let started = DriveClock.now
                            defer {
                                drive.observeDiagnosticDuration(DriveClock.now - started)
                                publishSurvey(survey)
                            }
                            try await survey.performNext(with: client)
                            guard !Task.isCancelled, id == runID else { return }
                        }
                    } else if recordsDrive && sceneIsActive {
                        try await drive.advanceDiagnostics(owner: id, client: client, adapter: configuredName,
                                                           firstObservation: firstObservedOnLink, source: source,
                                                           nextCoolantAt: nextCoolantAt)
                    }
                    let elapsed = Duration.seconds(max(0, DriveClock.now - cycleStartedAt))
                    if elapsed < pollDelay {
                        try await Task.sleep(for: pollDelay - elapsed)
                    }
                }
            } catch {
                guard !Task.isCancelled, id == runID else { return }
                finishSurvey(error.localizedDescription)
                if recordsDrive {
                    if let accepted = coolant, accepted.timestamp != lastCapturedCoolant,
                       client.latestDriveReadings[.coolant]?.timestamp == accepted.timestamp {
                        drive.captureInterruptedPrimary(owner: id, client: client)
                    }
                    await drive.lose(owner: id, reason: "link_lost", mayResume: true,
                                     linkError: error, failedCommand: client.lastCommand, background: !sceneIsActive)
                    guard !Task.isCancelled, id == runID else { return }
                    supportResponses = [:]
                }
                firstObservedOnLink = nil
                link.disconnect()
                transport = nil
                coolant = nil
                coolantSourceAmbiguous = false
                supplementary = nil
                warmup.interrupt()
                engine.interrupt()
                if let timeout = error as? SupplementaryTimeout {
                    supplementaryRecovery.record(timeout)
                    if timeout == .rpm { rpmRetryAt = .now.advanced(by: .seconds(30)) }
                }
                #if DEBUG
                let shouldRetry = source == .simulator ? simulatedBreak : autoConnect && pendingAdapterID == nil && targetID != nil
                if source == .simulator { simulatedBreak = false }
                #else
                let shouldRetry = autoConnect && pendingAdapterID == nil && targetID != nil
                #endif
                guard shouldRetry, source == .simulator || ble.permitsAutomaticRetry,
                      let seconds = retryBudget.nextDelay(inForeground: sceneIsActive) else {
                    finishFailure(error)
                    return
                }
                phase = .retrying
                status = "\(error.localizedDescription). Повтор через \(Int(seconds)) с"
                let hadActivity = activityIsRunning
                presentation.markActivityStale()
                refreshActivityState()
                if hadActivity, !activityIsRunning, activityWasAutomatic {
                    attemptedAutoActivity = false
                    activityWasAutomatic = false
                }
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                guard !Task.isCancelled, id == runID else { return }
                if !sceneIsActive || (source == .vehicle && !autoConnect) {
                    finishFailure(error)
                    return
                }
                if source == .vehicle { replaceBLE() }
            }
        }
    }

    private var backgroundBudgetExpired: Bool {
        backgroundSince.map { $0.duration(to: .now) >= .seconds(VehicleSessionPolicy.maximumBackgroundTime) } ?? false
    }

    private func pauseSession(_ message: String, engineStopped: Bool = false) {
        stopSession(engineStopped: engineStopped)
        if engineStopped { phase = .parked }
        status = message
    }

    private func finishFailure(_ error: Error) {
        if pendingAdapterID != nil {
            adapterSetupMessage = "Проверка не прошла. Проверьте питание и зажигание, затем обновите список."
            pendingAdapterID = nil
            pendingAdapterName = nil
            replaceBLE()
        }
        presentation.clearWidget()
        endActivity()
        phase = .failed
        status = "Нет данных. \(error.localizedDescription)"
        isRunning = false
        recoverAfterRadioPowerOn()
    }

    private func accept(_ reading: Reading, source: DataSource) {
        coolant = reading
        if tripStartedAt == nil { tripStartedAt = reading.timestamp }
        warmup.append(reading)
        history = warmup.points
        let oldLevel = monitor.level
        level = monitor.update(reading, at: Date())
        if source == .vehicle, allowsNotifications, level != .normal,
           (oldLevel == .normal || (oldLevel == .warning && level == .critical)) {
            let content = UNMutableNotificationContent()
            content.title = level == .critical ? "Критическая температура ОЖ" : "Высокая температура ОЖ"
            content.body = "\(Int(reading.value)) °C · " + (coolantSourceAmbiguous ? "ответчик не определён" : "ответ стандартного OBD")
            content.sound = .default
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            Task {
                try? await UNUserNotificationCenter.current().add(request)
            }
        }
    }
}

#if DEBUG
extension DashboardModel {
    static func preview(at now: Date, finalTemperature: Int = 92) -> DashboardModel {
        let model = DashboardModel()
        model.previewUsesSamples = true
        model.hasConfiguredAdapter = true
        model.thresholds = .standard
        model.monitor.apply(.standard)
        model.phase = .streaming
        model.isRunning = true
        model.status = "Данные предпросмотра"
        for index in 0...23 {
            if (8...11).contains(index) { continue }
            let progress = Double(index) / 23
            let temperature = 34 + (Double(finalTemperature) - 34) * (1 - pow(1 - progress, 2))
            model.accept(Reading(temperature.rounded(), at: now.addingTimeInterval(Double(index - 23) * 4)), source: .simulator)
        }
        if let coolant = model.coolant {
            model.supplementary = TelemetrySnapshot(source: .simulator, coolant: coolant, rpm: Reading(850, at: now),
                                                   voltage: Reading(14.2, at: now), voltageSource: .ecu)
        }
        return model
    }
}
#endif
