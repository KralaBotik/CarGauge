import CarGaugeCore
import Combine
import Foundation
import UserNotifications

enum MeasurementPhase {
    case idle, awaitingAdapter, connecting, streaming, retrying, failed, stopped, parked
}

@MainActor final class DashboardModel: ObservableObject {
    static let shared = DashboardModel()
    @Published private(set) var coolant: Reading?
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
    @Published var carPlayDiagnosticsEnabled = UserDefaults.standard.bool(forKey: "carPlayDiagnosticsEnabled") {
        didSet {
            UserDefaults.standard.set(carPlayDiagnosticsEnabled, forKey: "carPlayDiagnosticsEnabled")
            presentation.showsDiagnostics = carPlayDiagnosticsEnabled
        }
    }
    var widgetContainerAvailable: Bool { presentation.groupIsAvailable }
    #endif
    @Published private(set) var diagnosticReport: DiagnosticReport?
    @Published private(set) var diagnosticStorageMessage: String?
    private let diagnosticStore = DiagnosticLocalStore()
    private var survey: DiagnosticSurvey?
    private var surveyOwner: UUID?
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
        case .connecting: return pendingAdapterID == nil ? "Подключение…" : "Проверяем адаптер…"
        case .streaming: return coolant == nil ? "Нет ответа ЭБУ" : "Подключено"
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
    let carPlayJournal = CarPlayRuntimeJournal.journal
    var carPlayDiagnosticSession: UUID { runID }
    private var sceneJournalPhase: CarPlayDiagnosticJournal.Kind?
    private var didObserveEngineSession = false
    private var lastLoggedTelemetry: ContinuousClock.Instant?
    private var lastLoggedThermal: ThermalLevel?
    private var lastLoggedFuel: Bool?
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
    private var didPreparePresentation = false
    private var systemControlDeadline: ContinuousClock.Instant?
    private var systemControlRunningSample: Date?
    private var unverifiedControlOwner: UUID?
    private var isAwaitingSystemControl: Bool { systemControlDeadline.map { .now < $0 } ?? false }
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
        } ?? (args.contains("--diagnostic-survey-fixture") || drive.isFixture ? .warmup : nil)
        discoveryFixture = args.contains("--adapter-list-fixture")
        waitingFixture = args.contains("--adapter-waiting-fixture")
        if launchScenario != nil { hasConfiguredAdapter = true }
        #endif
        let saved = UserDefaults.standard.data(forKey: Self.thresholdsKey)
            .flatMap { try? JSONDecoder().decode(ThermalThresholds.self, from: $0) }
        thresholds = saved ?? .standard
        monitor.apply(thresholds)
        if source == .vehicle { diagnosticReport = diagnosticStore.latest() }
        #if !CARGAUGE_BASIC
        presentation.showsDiagnostics = carPlayDiagnosticsEnabled
        #endif
        presentation.onEvent = { [weak self] event, publication, id, sampleDate in
            guard let self else { return }
            let kind: CarPlayDiagnosticJournal.Kind
            switch event {
            case .started: kind = .activityStarted
            case .submitting: kind = .activityPublished
            case .updateReturned: kind = .activityUpdateReturned
            case .stale: kind = .activityStale
            case .ended: kind = .activityEnded
            }
            self.logCarPlay(kind, session: id, sampleDate: sampleDate, publication: publication)
            self.refreshActivityState()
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
        if active { ble.allowsSelectionScanning = true }
        let scene: CarPlayDiagnosticJournal.Kind = active ? .foreground : (background ? .background : .inactive)
        if scene != sceneJournalPhase {
            sceneJournalPhase = scene
            logCarPlay(scene)
        }
        if !active { finishSurvey("Приложение перестало быть активным") }
        if background {
            discoveryBLE.cancelDiscovery()
            if source == .vehicle, isRunning, (phase == .connecting || phase == .retrying),
               !canRecoverInBackground, !isAwaitingSystemControl {
                if pendingAdapterID != nil {
                    pendingAdapterID = nil
                    pendingAdapterName = nil
                    adapterSetupMessage = "Проверка прервана. Обновите список и выберите адаптер снова."
                }
                pauseSession("Подключение приостановлено", journalReason: .background)
            }
        }

        if !started {
            guard active else { return }
            started = true
            preparePresentationOnce()
            #if DEBUG
            if waitingFixture {
                hasConfiguredAdapter = true
                phase = .connecting
                isRunning = true
                return
            }
            #endif
            if !isRunning, !AutonomousStartProbe.shared.isEngaged,
               source == .simulator || (autoConnect && adapterPreferences.preferredID != nil) { start() }
            Task { await refreshNotificationPermission() }
            return
        }

        guard becameActive else { return }
        refreshActivityState()
        Task { await refreshNotificationPermission() }
        if expiredInBackground && source == .vehicle && isRunning && !isCheckingSelection {
            logCarPlay(.backgroundBudgetExhausted, reason: .timeLimit)
            pauseSession("Измерения в фоне приостановлены", journalReason: .timeLimit)
        }
        if isRunning, phase == .streaming,
           coolant?.isFresh(at: .now, maxAge: CarPlayActivityState.coolantLifetime) != true {
            coolant = nil
            supplementary = nil
            warmup.interrupt()
            presentation.setLinkStatus(ble: "Подключён", obd: "Нет свежего ответа")
            presentation.markTemperatureUnavailable()
        }
        if source == .vehicle, adapterPreferences.preferredID != nil, !isAdapterSetupOpen,
           autoConnect, !manuallyStopped, !isRunning, !AutonomousStartProbe.shared.isEngaged,
           (phase != .parked || returningFromBackground) {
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
                                         stationaryConfirmedByUser: true)
        surveyOwner = runID
        survey = candidate
        publishSurvey(candidate)
    }

    func cancelDiagnosticSurvey() { finishSurvey("Остановлено пользователем") }

    private func finishSurvey(_ reason: String) {
        guard let survey else { return }
        survey.interrupt(reason)
        publishSurvey(survey)
    }

    private func publishSurvey(_ work: DiagnosticSurvey) {
        guard survey === work || diagnosticReport?.id == work.report.id else { return }
        if work.report.state != .running, !work.isExecuting, survey === work {
            survey = nil
            let completed = work.report
            let owner = surveyOwner
            surveyOwner = nil
            Task { await drive.saveManual(completed, owner: owner) }
        }
        diagnosticReport = work.report
        do {
            try diagnosticStore.save(work.report)
            diagnosticStorageMessage = nil
        } catch {
            diagnosticStorageMessage = "Локальная запись недоступна. Сохраните отчёт через экспорт."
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
        AutonomousStartProbe.shared.cancel()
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
        let evidenceTarget = AutonomousStartProbe.shared.hasConsent ? adapterPreferences.verifiedID : nil
        discoveryBLE.discover(extended: extended, evidenceTarget: evidenceTarget)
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
        AutonomousStartProbe.shared.cancel()
        systemControlRunningSample = nil
        unverifiedControlOwner = nil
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
        ble.allowsSelectionScanning = sceneIsActive || !isAwaitingSystemControl
        let id = runID
        presentation.measurementSession = id
        didObserveEngineSession = false
        lastLoggedTelemetry = nil
        lastLoggedThermal = nil
        lastLoggedFuel = nil
        isRunning = true
        phase = .connecting
        status = "Подключение…"

        session = Task { [weak self] in
            await self?.run(id: id, targetID: targetID)
        }
    }

    func stop() {
        AutonomousStartProbe.shared.cancel()
        manuallyStopped = true
        pendingAdapterID = nil
        pendingAdapterName = nil
        logCarPlay(.pollStopped, reason: .manual)
        stopSession()
    }

    private func replaceBLE() {
        let replacement = BLETransport(targetID: pendingAdapterID ?? adapterPreferences.preferredID)
        replacement.allowsUnfilteredScan = sceneIsActive
        replacement.allowsSelectionScanning = sceneIsActive || !isAwaitingSystemControl
        ble = replacement
        observeRadioPower()
    }

    private func observeRadioPower() {
        let observedLink = ble
        observedLink.didReportBluetoothError = { [weak self, weak observedLink] code in
            guard let self, let observedLink, self.ble === observedLink else { return }
            self.logCarPlay(.bleError, reason: .coreBluetooth, code: code)
        }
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
        presentation.resetMeasurements()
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
        guard systemControlDeadline == nil else { return }
        startActivity(automatically: false)
    }

    func armAutonomousProbe() {
        let probe = AutonomousStartProbe.shared
        guard sceneIsActive, source == .vehicle, probe.hasConsent, !probe.isEngaged,
              adapterPreferences.verifiedID != nil, !isAdapterSetupOpen, systemControlDeadline == nil else { return }
        manuallyStopped = true
        stopSession()
        probe.arm()
    }

    private func preparePresentationOnce() {
        guard !didPreparePresentation else { return }
        didPreparePresentation = true
        presentation.cleanUpPreviousRun()
    }

    /// The sole caller is the system-performed LiveActivityIntent. The
    /// request stays inside this invocation, without a reusable background grant.
    func startFromSystemControl() async throws {
        guard source == .vehicle, adapterPreferences.verifiedID != nil, !isAdapterSetupOpen else {
            throw MonitoringControlError.adapterRequired
        }
        preparePresentationOnce()
        if presentation.hasActiveHandle { return }
        guard systemControlDeadline == nil else { throw MonitoringControlError.inProgress }
        let limit = ContinuousClock.now.advanced(by: .seconds(AutonomousStartProbePolicy.observationLimit))
        systemControlDeadline = limit
        systemControlRunningSample = nil
        let startedHere = !isRunning
        if startedHere {
            start(preservingHistory: true)
            unverifiedControlOwner = runID
            if !sceneIsActive { backgroundSince = .now }
        }
        let owner = runID
        var succeeded = false
        var failure: CarPlayDiagnosticJournal.Reason = .timeLimit
        logCarPlay(.monitoringControlInvoked)
        defer {
            systemControlDeadline = nil
            systemControlRunningSample = nil
            if !succeeded {
                logCarPlay(.monitoringControlFailed, session: owner, reason: failure)
                if startedHere, runID == owner { pauseSession("Мониторинг не начался", journalReason: .interrupted) }
            }
        }
        while ContinuousClock.now < limit {
            if Task.isCancelled {
                failure = .interrupted
                throw CancellationError()
            }
            guard runID == owner, isRunning, !isAdapterSetupOpen else {
                failure = .noData
                throw MonitoringControlError.noTelemetry
            }
            if presentation.hasActiveHandle {
                succeeded = true
                return
            }
            if let coolant, coolant.timestamp == systemControlRunningSample,
               coolant.isFresh(at: .now), presentation.canRequestFromSystemControl {
                do {
                    try presentation.requestFromSystemControl(coolant: coolant, level: level)
                } catch {
                    failure = TelemetryPresentation.controlFailureReason(error)
                    throw error
                }
                if unverifiedControlOwner == owner { unverifiedControlOwner = nil }
                attemptedAutoActivity = true
                activityWasAutomatic = false
                refreshActivityState()
                succeeded = true
                return
            }
            do { try await Task.sleep(for: .milliseconds(120)) }
            catch {
                failure = .interrupted
                throw error
            }
        }
        throw MonitoringControlError.noTelemetry
    }

    private enum MonitoringControlError: LocalizedError {
        case adapterRequired, noTelemetry, inProgress
        var errorDescription: String? {
            switch self {
            case .adapterRequired: "Сначала настройте OBD‑II адаптер в CarGauge."
            case .noTelemetry: "Свежие показания работающего двигателя не получены. Проверьте зажигание и адаптер."
            case .inProgress: "CarGauge уже запускает приборы."
            }
        }
    }

    private func startAutomaticActivityIfPossible() {
        #if !CARGAUGE_BASIC
        guard autoLiveActivity, !attemptedAutoActivity, !manuallyEndedActivity, sceneIsActive,
              systemControlDeadline == nil,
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
        var missingTemperatureReplies = 0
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
                phase = .connecting
                status = "Подключение…"
                adapterStage = "Связь по Bluetooth"
                logCarPlay(.bleConnecting)
                presentation.setLinkStatus(ble: "Подключение", obd: "Ожидание")
                try await link.connect()
                guard !Task.isCancelled, id == runID else { return }
                let connectedAt = Date()
                logCarPlay(didObserveEngineSession ? .bleRestored : .bleConnected)
                presentation.setLinkStatus(ble: "Подключён", obd: "Ожидание")
                adapterStage = "Проверка ELM327 и ЭБУ"
                try await client.initialize(voltageSource: supplementaryRecovery.initialVoltageSource)
                guard !Task.isCancelled, id == runID else { return }
                adapterIdentification = client.adapterIdentification
                firstObservedOnLink = nil
                lastCapturedCoolant = nil
                missingTemperatureReplies = 0
                if recordsDrive {
                    await drive.didConnect(owner: id, at: connectedAt)
                    guard !Task.isCancelled, id == runID else { return }
                }
                while !Task.isCancelled && id == runID {
                    if source == .vehicle, startedAt.duration(to: .now) >= .seconds(VehicleSessionPolicy.maximumSessionTime) {
                        logCarPlay(.sessionBudgetExhausted, reason: .timeLimit)
                        pauseSession("Длительный сеанс завершён", journalReason: .timeLimit)
                        return
                    }
                    if source == .vehicle, backgroundBudgetExpired {
                        logCarPlay(.backgroundBudgetExhausted, reason: .timeLimit)
                        pauseSession("Измерения в фоне приостановлены", journalReason: .timeLimit)
                        return
                    }
                    let reading: Reading
                    do {
                        reading = try await client.readCoolant()
                        missingTemperatureReplies = 0
                    } catch let error as OBDError where source == .vehicle && !ble.isClosed
                        && (error == .noData || error == .malformedResponse || error == .ambiguousResponse
                            || error == .unsupported) && missingTemperatureReplies < 3 {
                        guard !Task.isCancelled, id == runID else { return }
                        missingTemperatureReplies += 1
                        logCarPlay(.obdError, command: client.lastCommand,
                                   reason: error == .noData ? .noData : .invalidResponse)
                        presentation.setLinkStatus(ble: "Подключён", obd: "Нет данных")
                        presentation.markTemperatureUnavailable()
                        coolant = nil
                        supplementary = nil
                        status = "Нет свежего ответа ЭБУ"
                        warmup.interrupt()
                        engine.interrupt()
                        try await Task.sleep(for: VehicleSessionPolicy.pollInterval(inBackground: !sceneIsActive))
                        continue
                    }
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
                    phase = .streaming
                    didObserveEngineSession = true
                    presentation.setLinkStatus(ble: "Подключён", obd: "Есть ответ")
                    if selectedNewAdapter { completedAdapterSelection = UUID() }
                    adapterStage = "ELM327 и ЭБУ отвечают"
                    status = "Получены данные температуры"
                    accept(reading, source: source)
                    presentation.publish(coolant: reading, source: source, level: level)
                    startAutomaticActivityIfPossible()
                    logTelemetry(reading, level: level)
                    presentation.scheduleTemperaturePublication()
                    refreshActivityState()
                    if let retryAt = rpmRetryAt, ContinuousClock.now >= retryAt {
                        supplementaryRecovery.allowRPMRetry()
                        rpmRetryAt = nil
                    }
                    let readVoltage = !isAwaitingSystemControl
                        && (!recordsDrive || drive.shouldReadVoltage(at: DriveClock.now))
                    var snapshot = try await client.readSupplementary(source: source, coolant: reading,
                        skipping: supplementaryRecovery.skippedSensors, includeVoltage: readVoltage)
                    guard !Task.isCancelled, id == runID else { return }
                    if !readVoltage, let previous = supplementary, previous.voltage?.isFresh(at: .now) == true {
                        snapshot.voltage = previous.voltage
                        snapshot.voltageSource = previous.voltageSource
                    }
                    supplementary = snapshot
                    if isAwaitingSystemControl,
                       client.latestDriveReadings[.coolant]?.quality == .received,
                       client.latestDriveReadings[.rpm]?.quality == .received,
                       AutonomousStartProbePolicy.classify(coolant: reading, rpm: snapshot.rpm, at: .now) == .running {
                        systemControlRunningSample = reading.timestamp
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
                        pollDelay = VehicleSessionPolicy.pollInterval(inBackground: backgroundSince != nil)
                    }
                    #else
                    engineSample = (snapshot.rpm, .now)
                    pollDelay = VehicleSessionPolicy.pollInterval(inBackground: backgroundSince != nil)
                    #endif
                    let shouldPark = engine.shouldPark(after: engineSample.rpm, at: engineSample.at)
                    retryBudget.didCompleteCycle()
                    if recordsDrive, unverifiedControlOwner != id {
                        lastCapturedCoolant = reading.timestamp
                        try await drive.capture(owner: id, client: client, background: !sceneIsActive,
                                                thermal: level, thresholds: thresholds, engineStopped: shouldPark,
                                                allowBackgroundDiscovery: canRecoverInBackground) { [weak self] fuel in
                            guard let self, self.runID == id else { return }
                            self.presentation.recordFuel(fuel)
                            self.logFuel(fuel)
                        }
                        guard !Task.isCancelled, id == runID else { return }
                        supportResponses = drive.masks
                    }
                    presentation.publishActivityIfDue()
                    if shouldPark {
                        pauseSession("Обороты двигателя упали до нуля", engineStopped: true,
                                     journalReason: .engineOff)
                        return
                    }
                    if sceneIsActive, let survey {
                        defer { publishSurvey(survey) }
                        try await survey.performNext(with: client)
                        guard !Task.isCancelled, id == runID else { return }
                    } else if recordsDrive, sceneIsActive, unverifiedControlOwner != id {
                        try await drive.advanceDiagnostics(owner: id, client: client, adapter: configuredName,
                                                           firstObservation: firstObservedOnLink, source: source)
                    }
                    try await Task.sleep(for: pollDelay)
                }
            } catch {
                guard !Task.isCancelled, id == runID else { return }
                let timeout = error as? OBDError == .timeout || error is SupplementaryTimeout
                if let command = client.lastCommand {
                    logCarPlay(timeout ? .obdTimeout : .obdError, command: command,
                               reason: timeout ? .timeout : .transport)
                } else {
                    logCarPlay(.bleError, reason: timeout ? .timeout : .transport)
                }
                logCarPlay(.bleDisconnected, reason: timeout ? .timeout : .transport)
                presentation.setLinkStatus(ble: "Нет связи", obd: "Нет данных")
                presentation.markActivityStale()
                logFuel(nil)
                let accepted = coolant
                coolant = nil
                supplementary = nil
                warmup.interrupt()
                engine.interrupt()
                firstObservedOnLink = nil
                link.disconnect()
                transport = nil
                finishSurvey(error.localizedDescription)
                if recordsDrive {
                    if unverifiedControlOwner != id, let accepted, accepted.timestamp != lastCapturedCoolant,
                       client.latestDriveReadings[.coolant]?.timestamp == accepted.timestamp {
                        await drive.captureInterruptedPrimary(owner: id, client: client)
                    }
                    await drive.lose(owner: id, reason: "link_lost", mayResume: true)
                    guard !Task.isCancelled, id == runID else { return }
                    supportResponses = [:]
                }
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
                      let seconds = retryBudget.nextDelay(inForeground: sceneIsActive,
                                                          allowsBackgroundRecovery: canRecoverInBackground) else {
                    logCarPlay(.retryExhausted, reason: sceneIsActive ? .transport : .background)
                    finishFailure(error)
                    return
                }
                phase = .retrying
                status = "\(error.localizedDescription). Повтор через \(Int(seconds)) с"
                logCarPlay(.retryScheduled, reason: .transport, code: Int(seconds))
                let hadActivity = activityIsRunning
                refreshActivityState()
                if hadActivity, !activityIsRunning, activityWasAutomatic {
                    attemptedAutoActivity = false
                    activityWasAutomatic = false
                }
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                guard !Task.isCancelled, id == runID else { return }
                if (!sceneIsActive && !canRecoverInBackground) || (source == .vehicle && !autoConnect) {
                    finishFailure(error)
                    return
                }
                if source == .vehicle { replaceBLE() }
            }
        }
    }

    private var supportsActivityBluetooth: Bool {
        if #available(iOS 26, *) { return true }
        return false
    }

    private var canRecoverInBackground: Bool {
        VehicleSessionPolicy.allowsBackgroundReconnect(hasLiveActivity: presentation.hasActiveHandle,
            supportsActivityBluetooth: supportsActivityBluetooth,
            hasVerifiedTarget: adapterPreferences.verifiedID != nil && ble.selectedID == adapterPreferences.verifiedID,
            observedOnSession: didObserveEngineSession, selectingAdapter: pendingAdapterID != nil || isAdapterSetupOpen)
    }

    private var backgroundBudgetExpired: Bool {
        let seconds = VehicleSessionPolicy.backgroundTime(hasLiveActivity: presentation.hasActiveHandle,
                                                          supportsActivityBluetooth: supportsActivityBluetooth)
        return backgroundSince.map { $0.duration(to: .now) >= .seconds(seconds) } ?? false
    }

    private func pauseSession(_ message: String, engineStopped: Bool = false,
                              journalReason: CarPlayDiagnosticJournal.Reason) {
        logCarPlay(.pollStopped, reason: journalReason)
        stopSession(engineStopped: engineStopped)
        if engineStopped { phase = .parked }
        status = message
    }

    private func logTelemetry(_ reading: Reading, level: ThermalLevel) {
        let now = ContinuousClock.now
        if lastLoggedTelemetry.map({ $0.duration(to: now) >= .seconds(16) }) ?? true {
            lastLoggedTelemetry = now
            logCarPlay(.telemetry, sampleDate: reading.timestamp)
        }
        if lastLoggedThermal != level {
            lastLoggedThermal = level
            logCarPlay(.temperatureState, sampleDate: reading.timestamp, temperature: level)
        }
    }

    private func logFuel(_ reading: CarPlayFuelReading?) {
        let available = reading != nil
        guard available != lastLoggedFuel else { return }
        lastLoggedFuel = available
        logCarPlay(.fuelState, sampleDate: reading?.observedAt, fuelCurrent: available)
    }

    private func logCarPlay(_ kind: CarPlayDiagnosticJournal.Kind, session: UUID? = nil,
                            command: String? = nil, reason: CarPlayDiagnosticJournal.Reason? = nil,
                            code: Int? = nil, sampleDate: Date? = nil, temperature: ThermalLevel? = nil,
                            fuelCurrent: Bool? = nil, publication: UInt64? = nil) {
        guard source == .vehicle else { return }
        let id = session ?? runID
        let time = Date()
        Task {
            await carPlayJournal.record(kind, session: id, at: time, command: command, reason: reason,
                                        code: code, sampleDate: sampleDate, temperature: temperature,
                                        fuelCurrent: fuelCurrent, publication: publication, source: .vehicle)
        }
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
        warmup.append(reading, maximumGap: 8)
        history = warmup.points
        let oldLevel = monitor.level
        level = monitor.update(reading, at: Date())
        if source == .vehicle, allowsNotifications, level != .normal,
           (oldLevel == .normal || (oldLevel == .warning && level == .critical)) {
            let content = UNMutableNotificationContent()
            content.title = level == .critical ? "Критическая температура ОЖ" : "Высокая температура ОЖ"
            content.body = "\(Int(reading.value)) °C по данным ECU"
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
