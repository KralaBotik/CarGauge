import CarGaugeCore
import Combine
import Foundation
import UserNotifications

enum MeasurementPhase {
    case idle, awaitingAdapter, connecting, streaming, retrying, failed, stopped, parked
}

@MainActor final class DashboardModel: ObservableObject {
    static let shared = DashboardModel()
    @Published private(set) var coolant: Reading? {
        didSet {
            if coolant == nil {
                display = CoolantDisplay()
                badge = nil
            }
        }
    }
    @Published private(set) var supplementary: TelemetrySnapshot?
    @Published private(set) var history: [WarmupHistory.Point] = []
    private(set) var tripStartedAt: Date?
    @Published private(set) var level: ThermalLevel = .normal
    @Published private(set) var phase: MeasurementPhase = .idle
    @Published private(set) var scale = CoolantScale.load()
    @Published private(set) var badge: CoolantBadge?
    private var display = CoolantDisplay()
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
        case .parked where standby?.recoveringDrive == true: return "Восстанавливаем связь"
        case .parked: return standby?.phase == .held ? "Проверка приостановлена" : "Ожидание поездки"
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
    private var didRestoreStandby = false
    private var didPreparePresentation = false
    private var systemControlDeadline: ContinuousClock.Instant?
    private var lastRunProgress = DriveClock.now
    private var systemControlRunningSample: Date?
    private var unverifiedControlOwner: UUID?
    private var isAwaitingSystemControl: Bool { systemControlDeadline.map { .now < $0 } ?? false }
    private var started = false
    private var sceneIsActive = false
    private var backgroundSince: ContinuousClock.Instant?
    private var manuallyStopped = false
    private let waiter = AdapterWait()
    private static let standbyKey = "carGauge.daily-standby.v1"
    @Published private(set) var standby: AdapterStandby? {
        didSet {
            guard source == .vehicle else { return }
            if let standby { UserDefaults.standard.set(try? JSONEncoder().encode(standby), forKey: Self.standbyKey) }
            else { UserDefaults.standard.removeObject(forKey: Self.standbyKey) }
        }
    }
    var waitingForAdapter: Bool { standby?.phase == .waiting }
    var automaticMonitoring: Bool {
        get { standby != nil }
        set { configureStandby(enabled: newValue) }
    }
    var monitoringTargetID: UUID? {
        #if DEBUG
        if source == .simulator && drive.isFixture { return fixtureTarget }
        #endif
        return source == .vehicle ? adapterPreferences.verifiedID : nil
    }
    #if DEBUG
    private let fixtureTarget = UUID()
    #endif
    private var automaticSession: Bool {
        guard let standby, standby.adapter == monitoringTargetID, pendingAdapterID == nil else { return false }
        return standby.phase == .checking || standby.phase == .driving
    }
    private var evidence = EngineEvidenceWindow(start: DriveClock.now)
    private var recoveryExpiry: Task<Void, Never>?
    private var recoveryStability = RecoveryStability()
    private var driveStart = ContinuousClock.now
    private var connectingSince: Double?
    private var confirmedOnLink = false
    private var firstCurrent: Set<String> = []
    private var lastCurrent: [String: Reading] = [:]
    private var linkSince = DriveClock.now
    private var lastCommandWarning = -Double.infinity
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
        presentation.outside = drive.outside
        drive.outside.preferencesChanged = { [weak self] in
            guard let self, let coolant, coolant.isFresh(at: .now), phase == .streaming else { return }
            presentation.publish(coolant: coolant, source: source, level: level, badge: badge)
            presentation.publishActivityIfDue(force: true)
        }
        #endif
        presentation.onEvent = { [weak self] event, publication, id, sampleDate in
            guard let self else { return }
            let kind: CarPlayDiagnosticJournal.Kind
            switch event {
            case .started:
                kind = .activityStarted
                self.presentation.bindActivity(to: self.adapterPreferences.verifiedID)
            case .submitting: kind = .activityPublished
            case .updateReturned: kind = .activityUpdateReturned
            case .stale, .systemStale: kind = .activityStale
            case .ended: kind = .activityEnded
            case .observedEnd, .dismissed:
                // A delayed expiry must never end a later card.
                self.recoveryExpiry?.cancel()
                self.recoveryExpiry = nil
                kind = event == .dismissed ? .activityDismissed : .activityEndObserved
            }
            self.logCarPlay(kind, session: id, reason: event == .systemStale ? .systemStale : nil,
                            sampleDate: sampleDate, publication: publication)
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
        drive.outside.scene(active: active)
        presentation.isForeground = active
        ble.allowsUnfilteredScan = active
        if active { ble.allowsSelectionScanning = !automaticSession }
        let scene: CarPlayDiagnosticJournal.Kind = active ? .foreground : (background ? .background : .inactive)
        if scene != sceneJournalPhase {
            sceneJournalPhase = scene
            // App activation is observable. Device unlock itself is not
            // inferred from the scene transition.
            let age = isRunning ? min(86_400, max(0, DriveClock.now - lastRunProgress)) : nil
            logCarPlay(scene, code: age.map { Int($0 * 1000) }, sampleDate: coolant?.timestamp)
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

        if becameActive && (!started || returningFromBackground) {
            recheckInterruptedDriveOnOpen()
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
            if !isRunning, standby == nil, !manuallyStopped,
               source == .simulator || (autoConnect && adapterPreferences.preferredID != nil) { start() }
            startAutomaticActivityIfPossible()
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
           autoConnect, !manuallyStopped, !isRunning, standby == nil,
           (phase != .parked || returningFromBackground) {
            start(preservingHistory: true)
        } else {
            startAutomaticActivityIfPossible()
        }
    }

    /// Opening the app is not a departure signal. Only consume a previously
    /// earned, one-shot check. Never interrupt an in-flight recovery budget.
    private func recheckInterruptedDriveOnOpen() {
        guard source == .vehicle, autoConnect, !manuallyStopped, !isRunning,
              !isAdapterSetupOpen, pendingAdapterID == nil, !isAwaitingSystemControl,
              driveStart.duration(to: .now) < .seconds(VehicleSessionPolicy.maximumSessionTime),
              var plan = standby, plan.takeForegroundProbe(verified: monitoringTargetID, at: .now) else { return }
        standby = plan
        logCarPlay(.foregroundProbe, reason: .interrupted)
        status = "Повторно проверяем связь с автомобилем"
        waiter.expedite(plan)
        submitWait()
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

    func setScale(_ value: CoolantScale) throws {
        try value.save()
        scale = value
        refreshDisplay()
    }

    private func refreshDisplay() {
        display = CoolantDisplay()
        guard let coolant else { badge = nil; return }
        #if DEBUG
        if previewUsesSamples {
            badge = display.update(coolant, at: coolant.timestamp, scale: scale, alert: level)
            return
        }
        #endif
        guard coolant.isFresh(at: .now) else { badge = nil; return }
        badge = display.update(coolant, at: .now, scale: scale, alert: level)
        presentation.publish(coolant: coolant, source: source, level: level, badge: badge)
        presentation.publishActivityIfDue(force: true)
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
        refreshDisplay()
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
        waiter.cancel()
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
        let evidenceTarget = automaticMonitoring ? adapterPreferences.verifiedID : nil
        discoveryBLE.discover(extended: extended, evidenceTarget: evidenceTarget)
    }

    func leaveAdapterSetup() {
        guard isAdapterSetupOpen else { return }
        isAdapterSetupOpen = false
        discoveryBLE.cancelDiscovery()
        if isCheckingSelection {
            pendingAdapterID = nil
            pendingAdapterName = nil
            stopSession()
        }
        let resume = resumeAfterAdapterSetup
        resumeAfterAdapterSetup = false
        if resume, !isRunning, sceneIsActive, adapterPreferences.preferredID != nil {
            start(preservingHistory: true)
        } else if waitingForAdapter { submitWait() }
    }

    func resetAdapter() {
        pendingAdapterID = nil
        pendingAdapterName = nil
        standby = nil
        drive.outside.confirm(false)
        adapterPreferences.clear()
        stop()
        resetHistory()
        hasConfiguredAdapter = false
        configuredName = nil
        phase = .awaitingAdapter
        supportResponses = [:]
        status = "Выберите новый адаптер"
    }

    func start(preservingHistory: Bool = false, adopted: BLETransport? = nil) {
        waiter.cancel()
        lastRunProgress = DriveClock.now
        systemControlRunningSample = nil
        unverifiedControlOwner = nil
        let previousLevel = level
        let previousMonitor = monitor
        let targetID = pendingAdapterID ?? adapterPreferences.preferredID
        if !preservingHistory || pendingAdapterID != nil { supplementaryRecovery = SupplementaryRecovery() }
        let preserveCard = adopted != nil && standby?.recoveringDrive == true
        // The foreground check can arrive after the card ended. It still
        // belongs to the interrupted session and cannot reset its time limit.
        if adopted == nil || !preservingHistory || standby?.recovery == nil { driveStart = .now }
        recoveryStability = RecoveryStability()
        stopSession(resetBLE: false, preserveCard: preserveCard)
        if let adopted {
            ble = adopted
            observeRadioPower()
        } else if pendingAdapterID == nil, standby != nil { standby?.manualStart() }
        evidence = EngineEvidenceWindow(start: DriveClock.now)
        confirmedOnLink = false
        if !sceneIsActive && automaticSession { backgroundSince = .now }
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
        ble.restoreOnNewConnection = automaticSession
        ble.allowsSelectionScanning = !automaticSession && (sceneIsActive || !isAwaitingSystemControl)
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
        waiter.cancel()
        standby?.manualStop()
        manuallyStopped = true
        pendingAdapterID = nil
        pendingAdapterName = nil
        logCarPlay(.pollStopped, reason: .manual)
        stopSession()
    }

    private func replaceBLE() {
        let replacement = BLETransport(targetID: pendingAdapterID ?? adapterPreferences.preferredID)
        replacement.allowsUnfilteredScan = sceneIsActive
        replacement.restoreOnNewConnection = automaticSession
        replacement.allowsSelectionScanning = !automaticSession && (sceneIsActive || !isAwaitingSystemControl)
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
        guard standby == nil, phase == .failed, !isRunning, sceneIsActive, autoConnect, !manuallyStopped,
              !isAdapterSetupOpen, source == .vehicle, adapterPreferences.preferredID != nil,
              ble.diagnosticDetail == .poweredOff, ble.radioIsPoweredOn else { return }
        start(preservingHistory: true)
    }

    private func stopSession(resetBLE: Bool = true, engineStopped: Bool = false, preserveCard: Bool = false) {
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
        connectingSince = nil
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
        if preserveCard { presentation.markActivityStale() } else { endActivity() }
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

    func resumeMonitoringAtLaunch() {
        guard source == .vehicle, !didRestoreStandby else { return }
        didRestoreStandby = true
        logCarPlay(.processLaunched)
        if let data = UserDefaults.standard.data(forKey: Self.standbyKey),
           var saved = try? JSONDecoder().decode(AdapterStandby.self, from: data),
           saved.adapter == adapterPreferences.verifiedID {
            saved.restore(at: .now)
            standby = saved
            if saved.recoveringDrive && saved.recovery != nil { preparePresentationOnce() }
            manuallyStopped = saved.phase == .paused
            if manuallyStopped { phase = .stopped; status = "Остановлено вручную. Возобновите измерения на главном экране." }
            if saved.phase == .held { holdStandby(preserveForegroundProbe: true) }
        }
        submitWait()
    }

    private func configureStandby(enabled: Bool) {
        guard enabled != automaticMonitoring, !isAdapterSetupOpen else { return }
        guard enabled else {
            waiter.cancel()
            if recoveryExpiry != nil { endActivity() }
            standby = nil
            logCarPlay(.standbyDisabled, reason: .manual)
            if !isRunning { phase = .stopped; status = "Автоматическое ожидание выключено" }
            return
        }
        guard let target = monitoringTargetID else { return }
        var plan = AdapterStandby(adapter: target)
        manuallyStopped = false
        logCarPlay(.autonomyArmed)
        if isRunning {
            presentation.bindActivity(to: target)
            plan.manualStart()
            evidence = EngineEvidenceWindow(start: DriveClock.now)
            if confirmedOnLink { plan.engineObserved() }
        }
        standby = plan
        if !isRunning { submitWait() }
    }

    private func submitWait() {
        guard source == .vehicle, !isRunning, !isAdapterSetupOpen, !waiter.active else { return }
        if waitingForAdapter {
            phase = .parked
            status = "Ожидаем сохранённый адаптер. При появлении связи проверим обороты."
            if let delay = standby?.delay(at: .now), delay > 0 {
                status = "Пауза перед подключением до " + (Date.now + delay).formatted(date: .omitted, time: .shortened)
                    + ". Раньше — через автоматизацию CarPlay или вручную."
                logCarPlay(.standbyDelayed, code: Int(delay.rounded(.up)))
            }
        }
        if standby?.recoveringDrive == true { status = "Связь прервалась. Ждём возвращения адаптера." }
        let owner = runID
        waiter.wait(for: standby) { [weak self] event in
            guard let self, self.runID == owner, self.waitingForAdapter, !self.manuallyStopped else {
                if case .connected(let orphan) = event { orphan.disconnect() }
                self?.logCarPlay(.ignoredCallback, session: owner, reason: .staleOwner)
                return
            }
            self.handleWait(event)
        }
    }

    private func handleWait(_ event: AdapterWait.Event) {
        switch event {
        case .restored: logCarPlay(.autonomyRestored)
        case .waiting:
            if standby?.recoveringDrive == true {
                status = "Связь прервалась. Ждём возвращения адаптера."
            } else if let until = standby?.notBefore, until > .now {
                status = "Пауза до " + until.formatted(date: .omitted, time: .shortened)
                    + ". Раньше — через автоматизацию CarPlay или вручную."
            } else { status = "Ожидаем сохранённый адаптер. При появлении связи проверим обороты." }
            logCarPlay(.bleWaiting)
        case .trace(let kind, let reason, let code):
            logCarPlay(kind, reason: reason, code: code)
            if reason == .radioOff { status = "Включите Bluetooth. Ожидание возобновится автоматически." }
            if reason == .radioResetting { status = "Ждём перезапуска Bluetooth." }
            if reason == .peripheralMissing { status = "Ждём сохранённый адаптер." }
        case .failed(let reason, let code):
            logCarPlay(.bleError, reason: reason, code: code)
            switch reason {
            case .radioUnsupported, .radioUnauthorized, .invalidHandoff, .prematureConnection:
                holdStandby(reason)
                return
            default: break
            }
            if standby?.recoveringDrive == true {
                logCarPlay(.driveRecoveryFailed, reason: reason, code: code)
                if continueDriveRecovery(reason: reason) { return }
                if recoveryExpiry != nil { endActivity() }
            }
            if retryDeparture(reason) { return }
            logCarPlay(.adapterRetryExhausted, reason: reason)
            if standby?.hasSpare == true {
                let exhausted = standby?.recoveringDrive == true
                standby?.release(at: .now, linkLost: false, exhaustedDrive: exhausted)
                submitWait()
            } else { holdStandby(reason, preserveForegroundProbe: true) }
        case .connected(let link):
            guard !isRunning, !isAdapterSetupOpen, let identifier = link.selectedID,
                  standby?.takeConnection(identifier, verified: adapterPreferences.verifiedID, at: .now) == true else {
                link.disconnect()
                if !isRunning { holdStandby(.invalidHandoff) }
                return
            }
            logCarPlay(.handoff, code: standby?.departureRetries)
            preparePresentationOnce()
            let interrupted = standby?.continuesInterruptedDrive(at: .now) == true
            start(preservingHistory: interrupted, adopted: link)
            logCarPlay(.autonomyAdapterConnected)
        }
    }

    private func retryDeparture(_ reason: CarPlayDiagnosticJournal.Reason) -> Bool {
        guard var plan = standby, plan.adapter == monitoringTargetID, !manuallyStopped,
              !isAdapterSetupOpen, plan.retryDeparture(at: .now, pendingFailed: !isRunning) else { return false }
        if isRunning { stopSession() }
        standby = plan
        logCarPlay(.adapterRetry, reason: reason, code: plan.departureRetries)
        submitWait()
        return true
    }

    /// One budget covers a failed system connect, an ELM timeout after
    /// handoff and a drop before the recovered connection has stabilised.
    private func continueDriveRecovery(reason: CarPlayDiagnosticJournal.Reason) -> Bool {
        guard var plan = standby, plan.adapter == monitoringTargetID, !manuallyStopped,
              !isAdapterSetupOpen, plan.recovery != nil else { return false }
        let now = Date()
        guard driveStart.duration(to: .now) < .seconds(VehicleSessionPolicy.maximumSessionTime),
              plan.retryDrive(at: now, pendingFailed: !isRunning), let budget = plan.recovery else {
            logCarPlay(.driveRecoveryExhausted, reason: reason)
            return false
        }
        let keep = presentation.hasActiveHandle
        if keep && recoveryExpiry == nil { retainInterruptedCard(for: budget.remaining(at: now)) }
        if isRunning {
            logCarPlay(.pollStopped, reason: reason)
            stopSession(preserveCard: keep)
        }
        standby = plan
        logCarPlay(.driveRecoveryRetry, reason: reason, code: budget.attempt)
        submitWait()
        return true
    }

    private func holdStandby(_ reason: CarPlayDiagnosticJournal.Reason? = nil,
                             preserveForegroundProbe: Bool = false) {
        if recoveryExpiry != nil { endActivity() }
        standby?.hold(preserveForegroundProbe: preserveForegroundProbe)
        logCarPlay(.standbyHeld, reason: reason)
        phase = .parked
        switch reason {
        case .radioUnauthorized: status = "Разрешите Bluetooth для CarGauge в настройках iPhone."
        case .radioUnsupported: status = "Устройство не поддерживает Bluetooth LE."
        case .profileUnsupported: status = "Адаптер не поддерживается."
        default: status = "Автопроверка приостановлена. Следующий запуск — через автоматизацию CarPlay или вручную."
        }
    }

    private func returnToStandby(linkLost: Bool = false, exhaustedDrive: Bool = false) {
        guard automaticSession else { return }
        standby?.release(at: .now, linkLost: linkLost, exhaustedDrive: exhaustedDrive)
        if waitingForAdapter { submitWait() } else { holdStandby() }
    }

    private func preparePresentationOnce() {
        guard !didPreparePresentation else { return }
        didPreparePresentation = true
        presentation.cleanUpPreviousRun(recovering: standby, verified: adapterPreferences.verifiedID)
        if presentation.hasActiveHandle, let recovery = standby?.recovery {
            retainInterruptedCard(for: recovery.remaining(at: .now))
        }
        refreshActivityState()
    }

    /// No grant is saved. Only a system invocation can enter this path.
    func resumeFromTripSignal() async throws {
        resumeMonitoringAtLaunch()
        guard source == .vehicle, !isAdapterSetupOpen, !manuallyStopped,
              pendingAdapterID == nil, var plan = standby else {
            logCarPlay(.tripSignalIgnored, reason: .denied)
            return
        }
        let tick = DriveClock.now
        let silence = max(0, tick - lastRunProgress)
        logCarPlay(.tripSignalReceived, reason: sceneIsActive ? nil : .background,
                   code: Int(min(86400, silence) * 1000))
        guard !isAwaitingSystemControl else { logCarPlay(.tripSignalDuplicate); return }
        systemControlDeadline = nil
        // A just-started BLE operation is progress for ownership only. It
        // cannot freshen coolant, RPM or the last engine observation.
        let progress = phase == .connecting ? max(lastRunProgress, connectingSince ?? 0) : lastRunProgress
        let action = plan.tripSignal(verified: adapterPreferences.verifiedID, running: isRunning,
                                     at: .now, silence: tick - progress)
        switch action {
        case .ignore: logCarPlay(.tripSignalIgnored, reason: .denied); return
        case .duplicate: logCarPlay(.tripSignalDuplicate); return
        case .join:
            if standby != plan { standby = plan }
            logCarPlay(.tripSignalJoined)
        case .awaitAdapter, .expedite, .replaceStalled:
            if action == .replaceStalled {
                logCarPlay(.tripSignalReplaced, reason: .stale)
                logCarPlay(.pollStopped, reason: .stale)
                stopSession()
            }
            standby = plan
            logCarPlay(action == .expedite ? .tripSignalExpedited : .tripSignalWaiting)
            if action == .expedite { waiter.expedite(plan) }
            else { waiter.update(plan) }
            submitWait()
        }
        // BLE remains armed independently, including on ActivityKit failure.
        guard autoLiveActivity else { logCarPlay(.tripActivitySkipped, reason: .denied); return }
        try await performMonitoringControl(automatic: true)
    }

    func startFromSystemControl() async throws {
        resumeMonitoringAtLaunch()
        try await performMonitoringControl(automatic: false)
    }

    private func performMonitoringControl(automatic: Bool) async throws {
        guard source == .vehicle, let target = adapterPreferences.verifiedID, !isAdapterSetupOpen else {
            throw MonitoringControlError.adapterRequired
        }
        preparePresentationOnce()
        if presentation.hasActiveHandle && isRunning {
            if automatic { logCarPlay(.tripActivityReused) }
            return
        }
        guard systemControlDeadline == nil else { throw MonitoringControlError.inProgress }
        let limit = ContinuousClock.now.advanced(by: .seconds(AutonomousStartProbePolicy.observationLimit))
        systemControlDeadline = limit
        defer { if systemControlDeadline == limit { systemControlDeadline = nil } }
        logCarPlay(.monitoringControlInvoked)
        let startedHere = !automatic && !isRunning
        if startedHere {
            start(preservingHistory: true)
            if !automaticSession { unverifiedControlOwner = runID }
            if !sceneIsActive { backgroundSince = .now }
        }
        var owner = runID
        var succeeded = false
        var failure: CarPlayDiagnosticJournal.Reason = .timeLimit
        defer {
            if !succeeded {
                logCarPlay(.monitoringControlFailed, session: owner, reason: failure)
                if startedHere, runID == owner, !automaticSession { pauseSession("Мониторинг не начался", journalReason: .interrupted) }
            }
        }
        while ContinuousClock.now < limit {
            if Task.isCancelled {
                failure = .interrupted
                throw CancellationError()
            }
            // The grant belongs to this invocation and adapter, not to the
            // first transport. A failed handshake can change the run ID.
            if automatic {
                guard systemControlDeadline == limit, adapterPreferences.verifiedID == target,
                      !manuallyStopped, !isAdapterSetupOpen, standby?.adapter == target,
                      pendingAdapterID == nil, source == .vehicle else {
                    failure = .interrupted
                    throw MonitoringControlError.noTelemetry
                }
                if !isRunning && waitingForAdapter {
                    failure = .intentExpired
                    do { try await Task.sleep(for: .milliseconds(120)) }
                    catch { failure = .interrupted; throw error }
                    continue
                }
                guard automaticSession else {
                    failure = .pendingAdapter
                    throw MonitoringControlError.noTelemetry
                }
                owner = runID
                failure = .timeLimit
            }
            guard runID == owner, isRunning, !isAdapterSetupOpen else {
                failure = .noData
                throw MonitoringControlError.noTelemetry
            }
            if automatic && (!autoLiveActivity || manuallyEndedActivity || !automaticSession || standby?.adapter != target) {
                logCarPlay(.tripActivitySkipped, reason: .denied)
                succeeded = true
                return
            }
            if presentation.hasActiveHandle {
                if automatic { logCarPlay(.tripActivityReused) }
                succeeded = true
                return
            }
            if let coolant, coolant.timestamp == systemControlRunningSample,
               AutonomousStartProbePolicy.classify(coolant: coolant, rpm: supplementary?.rpm, at: .now) == .running,
               presentation.canRequestFromSystemControl {
                do {
                    try presentation.requestFromSystemControl(coolant: coolant, level: level, badge: badge)
                } catch {
                    failure = TelemetryPresentation.controlFailureReason(error)
                    throw error
                }
                if unverifiedControlOwner == owner { unverifiedControlOwner = nil }
                attemptedAutoActivity = true
                activityWasAutomatic = automatic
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
              systemControlDeadline == nil, !automaticSession || confirmedOnLink,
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
                return (coolant, self.level, self.badge)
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

    /// Only keep an existing, stale card across the bounded drive
    /// recovery. Never request a new card from a Bluetooth callback.
    private func retainInterruptedCard(for remaining: TimeInterval) {
        recoveryExpiry?.cancel()
        let deadline = ContinuousClock.now.advanced(by: .seconds(remaining))
        recoveryExpiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            guard !Task.isCancelled, let self else { return }
            self.logCarPlay(.driveRecoveryExpired, reason: .timeLimit)
            self.endActivity()
        }
    }

    private func endActivity() {
        recoveryExpiry?.cancel()
        recoveryExpiry = nil
        if presentation.hasActiveHandle {
            logCarPlay(.activityEndRequested, session: presentation.measurementSession)
        }
        presentation.endActivity()
        activityIsRunning = false
        activityWasAutomatic = false
    }

    private func run(id: UUID, targetID: UUID?) async {
        var retryBudget = VehicleRetryBudget()
        let source = source
        let recordsDrive = source == .vehicle || drive.isFixture
        let startedAt = driveStart
        var engine = EngineIdleMonitor()
        var lastCapturedCoolant: Date?
        var missingTemperatureReplies = 0
        var lastCompletion: Double?
        var nextScheduled: Double?
        var lastNoData = Set<String>()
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
            #if DEBUG
            let client: ELM327Client
            if let fixture = link as? SimulatedTransport {
                client = ELM327Client(transport: fixture, tick: { fixture.wireTime })
            } else {
                client = ELM327Client(transport: link)
            }
            #else
            let client = ELM327Client(transport: link)
            #endif
            client.onCommand = { [weak self] command, duration, ok in
                guard let self, self.runID == id, ok, duration >= 1,
                      DriveClock.now - self.lastCommandWarning >= 10 else { return }
                self.lastCommandWarning = DriveClock.now
                self.logCarPlay(.commandSlow, command: command, code: Int(duration * 1000))
            }
            confirmedOnLink = false
            supplementaryRecovery.beginLink()
            nextScheduled = nil
            lastCompletion = nil
            lastNoData = []
            do {
                phase = .connecting
                status = "Подключение…"
                adapterStage = "Связь по Bluetooth"
                connectingSince = DriveClock.now
                logCarPlay(.bleConnecting)
                presentation.setLinkStatus(ble: "Подключение", obd: "Ожидание")
                try await link.connect()
                guard !Task.isCancelled, id == runID else { return }
                let connectedAt = Date()
                linkSince = DriveClock.now
                firstCurrent.removeAll()
                lastCurrent.removeAll()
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
                    drive.outside.connect(source == .vehicle ? targetID : nil)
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
                    let cycleStartedAt = DriveClock.now
                    if let nextScheduled, cycleStartedAt - nextScheduled >= 2 {
                        logCarPlay(.executionGap, reason: sceneIsActive ? .unknown : .background,
                                   code: Int((cycleStartedAt - nextScheduled) * 1000))
                    }
                    nextScheduled = nil
                    let regularPeriod = drive.pollPeriod(inBackground: backgroundSince != nil)
                    let nextCoolantAt = cycleStartedAt + regularPeriod
                    checkFreshness()
                    let reading: Reading
                    do {
                        reading = try await client.readCoolant()
                        missingTemperatureReplies = 0
                    } catch let error as OBDError where source == .vehicle && !ble.isClosed
                        && (error == .noData || error == .malformedResponse || error == .ambiguousResponse
                            || error == .unsupported) && missingTemperatureReplies < 3 {
                        guard !Task.isCancelled, id == runID else { return }
                        missingTemperatureReplies += 1
                        if recordsDrive, unverifiedControlOwner != id {
                            let quality: DriveReading.Quality = switch error {
                            case .noData: .noData
                            case .ambiguousResponse: .ambiguous
                            case .unsupported: .unsupported
                            default: .malformed
                            }
                            drive.coolantMissing(owner: id, quality: quality)
                        }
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
                    if let lastCompletion, DriveClock.now - lastCompletion >= 5 {
                        logCarPlay(.coolantGap, command: "0105", reason: .stale,
                                   code: Int((DriveClock.now - lastCompletion) * 1000), sampleDate: reading.timestamp)
                    }
                    lastCompletion = DriveClock.now
                    lastRunProgress = DriveClock.now
                    noteCurrent(reading, command: "0105")
                    if firstObservedOnLink == nil { firstObservedOnLink = receivedAt }
                    let selectedNewAdapter = pendingAdapterID != nil
                    if let targetID, source == .vehicle {
                        let changedAdapter = adapterPreferences.verifiedID != targetID
                        let name = pendingAdapterName ?? ble.connectedName
                        if changedAdapter || selectedNewAdapter || (configuredName == nil && name != nil) {
                            guard adapterPreferences.confirm(id: targetID, name: name,
                                                             coolant: reading, at: receivedAt) else { throw OBDError.noData }
                            if selectedNewAdapter && changedAdapter {
                                standby = nil
                                resetHistory()
                                monitor = OverheatMonitor()
                                monitor.apply(thresholds)
                            }
                            if selectedNewAdapter && standby?.adapter == targetID { standby?.manualStart() }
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
                    if recordsDrive, unverifiedControlOwner != id {
                        drive.observeCoolant(owner: id, reading: client.latestDriveReadings[.coolant], thresholds: thresholds)
                    }
                    presentation.publish(coolant: reading, source: source, level: level, badge: badge)
                    startAutomaticActivityIfPossible()
                    logTelemetry(reading, level: level)
                    presentation.publishActivityIfDue()
                    refreshActivityState()
                    supplementaryRecovery.retryDue(at: DriveClock.now)
                    let readVoltage = !isAwaitingSystemControl && supplementaryRecovery.allowsVoltage
                        && (!recordsDrive || drive.shouldReadVoltage(at: DriveClock.now))
                    var snapshot = try await client.readSupplementary(source: source, coolant: reading,
                        skipping: supplementaryRecovery.skippedSensors, includeVoltage: readVoltage,
                        nextCoolantAt: nextCoolantAt) { [weak self] rpm in
                            guard let self, self.runID == id, !Task.isCancelled else { return }
                            let previous = self.supplementary
                            self.supplementary = TelemetrySnapshot(source: source, coolant: reading, rpm: rpm,
                                voltage: previous?.voltage.flatMap { $0.isFresh(at: .now) ? $0 : nil },
                                voltageSource: previous?.voltageSource ?? .ecu)
                            if let rpm {
                                self.noteCurrent(rpm, command: "010C")
                                self.supplementaryRecovery.received(.rpm)
                                lastNoData.remove("010C")
                            } else if let failure = client.rpmFailure, lastNoData.insert("010C").inserted {
                                self.logCarPlay(.inputUnavailable, command: "010C",
                                                reason: failure == .noData ? .noData : .invalidResponse)
                            }
                            let observation = client.engineObservation(coolant: reading, rpm: rpm, at: .now)
                            let observedAt = DriveClock.now
                            self.supplementaryRecovery.primaryPair(running: observation == .running)
                            self.evidence.observe(observation, now: observedAt)
                            if self.automaticSession, self.standby?.recovery != nil,
                               self.recoveryStability.observe(observation, at: observedAt) {
                                self.standby?.stableDriveObserved()
                                self.logCarPlay(.driveRecoveryStable, sampleDate: rpm?.timestamp)
                            }
                            self.systemControlRunningSample = observation == .running ? reading.timestamp : nil
                            if observation == .running {
                                if !self.confirmedOnLink {
                                    self.confirmedOnLink = true
                                    self.logCarPlay(.autonomyEngineObserved, sampleDate: rpm?.timestamp)
                                    if self.automaticSession {
                                        if self.standby?.recoveringDrive == true {
                                            self.recoveryExpiry?.cancel()
                                            self.recoveryExpiry = nil
                                            self.logCarPlay(.driveRecoveryResumed, sampleDate: rpm?.timestamp)
                                        }
                                        self.standby?.engineObserved()
                                        if !self.sceneIsActive && !self.presentation.hasActivity && !self.isAwaitingSystemControl {
                                            self.logCarPlay(.autonomyActivityNeedsUserAction)
                                        }
                                    }
                                    self.startAutomaticActivityIfPossible()
                                }
                            }
                        }
                    guard !Task.isCancelled, id == runID else { return }
                    drive.observePrimaryDuration(DriveClock.now - cycleStartedAt)
                    if let voltage = snapshot.voltage {
                        noteCurrent(voltage, command: snapshot.voltageSource == .ecu ? "0142" : "ATRV")
                        supplementaryRecovery.received(.voltage)
                        lastNoData.remove("voltage")
                    } else if client.attemptedVoltage && lastNoData.insert("voltage").inserted {
                        logCarPlay(.inputUnavailable, command: client.lastCommand, reason: .noData)
                    }
                    if !client.attemptedVoltage, let previous = supplementary, previous.voltage?.isFresh(at: .now) == true {
                        snapshot.voltage = previous.voltage
                        snapshot.voltageSource = previous.voltageSource
                    }
                    supplementary = snapshot
                    checkFreshness()
                    let engineSample: (rpm: Reading?, at: Date)
                    var fixtureDelay: Duration? = nil
                    #if DEBUG
                    if diagnosticFixture {
                        engineSample = (snapshot.rpm, .now)
                        fixtureDelay = .milliseconds(120)
                    } else if launchScenario == .engineOff {
                        // XCTest can suspend the simulator between samples. Drive this fixture by sample count.
                        engineFixtureTime += 2
                        engineSample = (snapshot.rpm.map { Reading($0.value, at: engineFixtureTime) }, engineFixtureTime)
                        fixtureDelay = .milliseconds(150)
                    } else {
                        engineSample = (snapshot.rpm, .now)
                    }
                    #else
                    engineSample = (snapshot.rpm, .now)
                    #endif
                    let observation = client.engineObservation(coolant: reading, rpm: snapshot.rpm, at: .now)
                    let validRPM = observation == .insufficient ? nil : engineSample.rpm
                    let shouldPark = engine.shouldPark(after: validRPM, at: engineSample.at)
                    let evaluatedAt = DriveClock.now
                    let noEngineEvidence = evidence.expired(at: evaluatedAt) && !evidence.canRevalidate(at: evaluatedAt)
                    if !automaticSession || observation == .running { retryBudget.didCompleteCycle() }
                    if recordsDrive, unverifiedControlOwner != id {
                        lastCapturedCoolant = reading.timestamp
                        try await drive.capture(owner: id, client: client, background: !sceneIsActive,
                                                thermal: level, thresholds: thresholds, engineStopped: shouldPark,
                                                allowBackgroundDiscovery: canRecoverInBackground,
                                                nextCoolantAt: nextCoolantAt - (survey == nil ? 0 : drive.diagnosticReserve)) { [weak self] fuel in
                            guard let self, self.runID == id else { return }
                            self.logFuel(fuel)
                        }
                        guard !Task.isCancelled, id == runID else { return }
                        supportResponses = drive.masks
                    }
                    presentation.publishActivityIfDue()
                    if shouldPark {
                        logCarPlay(.autonomyEngineStopped, command: "010C", reason: .engineOff, sampleDate: snapshot.rpm?.timestamp)
                        pauseSession("Обороты двигателя упали до нуля", engineStopped: true,
                                     journalReason: .engineOff)
                        return
                    }
                    if automaticSession && noEngineEvidence {
                        logCarPlay(.engineUnconfirmed, command: "010C", reason: .noData)
                        pauseSession("Работа двигателя не подтверждена", journalReason: .noData)
                        return
                    }
                    let diagnosticStart = DriveClock.now
                    let fits = fixtureDelay != nil || drive.hasDiagnosticBudget(until: nextCoolantAt)
                    if sceneIsActive, fits, let survey {
                        defer {
                            drive.observeDiagnosticDuration(DriveClock.now - diagnosticStart)
                            publishSurvey(survey)
                        }
                        try await survey.performNext(with: client)
                        guard !Task.isCancelled, id == runID else { return }
                    } else if recordsDrive, sceneIsActive, fits, unverifiedControlOwner != id {
                        defer { drive.observeDiagnosticDuration(DriveClock.now - diagnosticStart) }
                        try await drive.advanceDiagnostics(owner: id, client: client, adapter: configuredName,
                                                           firstObservation: firstObservedOnLink, source: source)
                    }
                    if !sceneIsActive, backgroundSince != nil, recordsDrive, canRecoverInBackground,
                       unverifiedControlOwner != id, observation == .running, level == .normal, survey == nil {
                        try await drive.collectBackgroundObservation(owner: id, client: client, nextCoolantAt: nextCoolantAt)
                        guard !Task.isCancelled, id == runID else { return }
                    }
                    let finished = DriveClock.now
                    if finished - nextCoolantAt > 1, finished - lastCommandWarning >= 10 {
                        lastCommandWarning = finished
                        logCarPlay(.pollOverrun, command: client.lastCommand, code: Int((finished - nextCoolantAt) * 1000))
                    }
                    nextScheduled = max(nextCoolantAt, finished)
                    try await Task.sleep(for: fixtureDelay ?? .seconds(max(0, nextCoolantAt - finished)))
                }
            } catch {
                guard !Task.isCancelled, id == runID else { return }
                let interruptedAt = DriveClock.now
                let recheck = confirmedOnLink && evidence.canRevalidate(at: interruptedAt)
                if automaticSession, let age = evidence.ageOfRunningSample(at: interruptedAt) {
                    logCarPlay(.engineEvidenceAge, reason: evidence.expired(at: interruptedAt) ? .stale : nil,
                               code: Int(min(age, 86_400) * 1000), sampleDate: supplementary?.rpm?.timestamp)
                }
                evidence.disconnected(at: interruptedAt)
                let timeout = error as? OBDError == .timeout || error is SupplementaryTimeout
                let reason: CarPlayDiagnosticJournal.Reason
                switch error as? OBDError {
                case .noData: reason = .noData
                case .malformedResponse, .ambiguousResponse, .unsupported: reason = .invalidResponse
                default:
                    switch ble.diagnosticDetail {
                    case .unauthorized: reason = .radioUnauthorized
                    case .poweredOff: reason = .radioOff
                    case .resetting: reason = .radioResetting
                    case .unavailable: reason = .radioUnsupported
                    case .unsupportedProfile: reason = .profileUnsupported
                    default: reason = timeout ? .timeout : .transport
                    }
                }
                if let command = client.lastCommand {
                    if timeout, let progress = (link as? BLETransport)?.exchangeProgress {
                        let timing = progress.timing(at: interruptedAt)
                        logCarPlay(.bleExchangePhase, command: command, reason: progress.stage, code: timing.quietMS)
                        logCarPlay(.bleDeadlineOverrun, command: command, code: timing.overdueMS)
                        if let lastCompletion {
                            logCarPlay(.lastCoolantAge, command: "0105",
                                       code: Int(min(86_400, max(0, interruptedAt - lastCompletion)) * 1000))
                        }
                    }
                    let elapsed = client.lastCommandDuration.map { Int(max(0, min(86_400, $0)) * 1000) }
                    logCarPlay(timeout ? .obdTimeout : .obdError, command: command, reason: reason, code: elapsed)
                } else {
                    logCarPlay(.bleError, reason: reason)
                }
                logCarPlay(ble.didObserveDisconnect ? .bleDisconnected : .linkReleased, reason: reason)
                presentation.setLinkStatus(ble: "Нет связи", obd: "Нет данных")
                presentation.markActivityStale()
                logFuel(nil)
                let accepted = coolant
                systemControlRunningSample = nil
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
                    if timeout == .adapterVoltage { logCarPlay(.voltageDeferred, command: "ATRV", reason: .timeout) }
                }
                #if DEBUG
                let shouldRetry = source == .simulator ? simulatedBreak : (autoConnect || automaticSession) && pendingAdapterID == nil && targetID != nil
                if source == .simulator { simulatedBreak = false }
                #else
                let shouldRetry = (autoConnect || automaticSession) && pendingAdapterID == nil && targetID != nil
                #endif
                let singleCheck = !confirmedOnLink && standby?.hasSpare == false && standby?.departureRetries == nil
                let avoidWake = automaticSession && (singleCheck || evidence.lastWasZero ||
                    (!recheck && (evidence.expired(at: DriveClock.now)
                    || (!evidence.lostWhileRunning && (error as? OBDError) == .noData))))
                // A powered-off radio cannot reconnect in the transport.
                // Keep one passive manager for the next poweredOn instead.
                let canRearm = ble.permitsAutomaticRetry || reason == .radioOff
                if automaticSession && [.radioUnauthorized, .radioUnsupported, .profileUnsupported].contains(reason) {
                    logCarPlay(.pollStopped, reason: reason)
                    stopSession()
                    holdStandby(reason)
                    return
                }
                if automaticSession, driveStart.duration(to: .now) >= .seconds(VehicleSessionPolicy.maximumSessionTime) {
                    logCarPlay(.sessionBudgetExhausted, reason: .timeLimit)
                    pauseSession("Длительный сеанс завершён", journalReason: .timeLimit)
                    return
                }
                if automaticSession, standby?.recovery != nil {
                    // Do not allocate a fresh foreground/background retry
                    // budget each time a restored GATT connection fails.
                    if !confirmedOnLink {
                        logCarPlay(.driveRecoveryHandshakeFailed, command: client.lastCommand, reason: reason)
                    }
                    if shouldRetry, !avoidWake, canRearm,
                       continueDriveRecovery(reason: reason) { return }
                    logCarPlay(.pollStopped, reason: reason)
                    stopSession()
                    returnToStandby(exhaustedDrive: shouldRetry && !avoidWake && canRearm)
                    return
                }
                if automaticSession, shouldRetry, !avoidWake, canRearm {
                    // Activation can precede the late delegate, or the scene can
                    // sleep again immediately. Register one system wait in either
                    // order instead of leaving a foreground timer responsible.
                    if recheck || evidence.lostWhileRunning, var plan = standby,
                       plan.beginBackgroundRecovery(at: .now) {
                        // Register a delayed system connection now. A sleeping
                        // process cannot initiate a connection on a Swift timer.
                        let keep = presentation.hasActiveHandle
                        if keep { retainInterruptedCard(for: AdapterStandby.Recovery.lifetime) }
                        if recheck { logCarPlay(.driveRevalidation, command: client.lastCommand, reason: reason) }
                        logCarPlay(.driveRecoveryWaiting, reason: reason, code: 2)
                        stopSession(preserveCard: keep)
                        standby = plan
                        submitWait()
                        return
                    }
                    if !confirmedOnLink, standby?.departureRetries != nil {
                        if retryDeparture(reason) { return }
                        logCarPlay(.adapterRetryExhausted, reason: reason)
                        stopSession()
                        returnToStandby()
                        return
                    }
                }
                guard shouldRetry, !avoidWake, source == .simulator || ble.permitsAutomaticRetry,
                      let seconds = retryBudget.nextDelay(inForeground: sceneIsActive,
                                                          allowsBackgroundRecovery: canRecoverInBackground) else {
                    logCarPlay(.retryExhausted, reason: sceneIsActive ? .transport : .background)
                    if automaticSession {
                        // Only a proved running engine buys the short lost-link recovery.
                        let remaining = evidence.recoveryRemaining(at: DriveClock.now)
                        let recoverSoon = remaining > 0 && standby?.phase == .driving && standby?.hasSpare == true
                        let keepCard = recoverSoon && presentation.hasActiveHandle
                        if recoverSoon {
                            logCarPlay(.driveRecoveryWaiting, reason: timeout ? .timeout : .transport,
                                       code: Int(remaining.rounded(.up)))
                        }
                        if keepCard { retainInterruptedCard(for: AdapterStandby.Recovery.lifetime) }
                        logCarPlay(.pollStopped, reason: timeout ? .timeout : .transport)
                        stopSession(preserveCard: keepCard)
                        returnToStandby(linkLost: recoverSoon)
                    } else { finishFailure(error) }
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
                let due = DriveClock.now + seconds
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                guard !Task.isCancelled, id == runID else { return }
                let late = max(0, DriveClock.now - due)
                logCarPlay(.retryWoke, code: Int(min(86400, late) * 1000))
                if automaticSession, evidence.expired(at: DriveClock.now) {
                    logCarPlay(.retrySuppressed, reason: .stale)
                    stopSession()
                    returnToStandby()
                    return
                }
                if (!sceneIsActive && !canRecoverInBackground) || (source == .vehicle && !autoConnect && !automaticSession) {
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
        if automaticSession && !isAdapterSetupOpen { return true }
        return VehicleSessionPolicy.allowsBackgroundReconnect(hasLiveActivity: presentation.hasActiveHandle,
            supportsActivityBluetooth: supportsActivityBluetooth,
            hasVerifiedTarget: adapterPreferences.verifiedID != nil && ble.selectedID == adapterPreferences.verifiedID,
            observedOnSession: didObserveEngineSession, selectingAdapter: pendingAdapterID != nil || isAdapterSetupOpen)
    }

    private var backgroundBudgetExpired: Bool {
        if automaticSession { return false } // Four-hour run cap and RPM watchdog apply independently.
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
        if automaticSession {
            if journalReason == .timeLimit { holdStandby() }
            else { returnToStandby() }
        }
    }

    private func checkFreshness() {
        for (command, value) in lastCurrent where !value.isFresh(at: .now) {
            logCarPlay(.pidStale, command: command, reason: .stale, sampleDate: value.timestamp)
            lastCurrent.removeValue(forKey: command)
        }
    }

    private func noteCurrent(_ value: Reading, command: String) {
        checkFreshness()
        if lastCurrent[command] == nil {
            let first = firstCurrent.insert(command).inserted
            logCarPlay(first ? .pidFirstValue : .pidRecovered, command: command,
                       code: first ? Int((DriveClock.now - linkSince) * 1000) : nil, sampleDate: value.timestamp)
        }
        lastCurrent[command] = value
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
        let now: Date
        #if DEBUG
        now = previewUsesSamples ? reading.timestamp : Date()
        #else
        now = Date()
        #endif
        level = monitor.update(reading, at: now)
        badge = display.update(reading, at: now, scale: scale, alert: level)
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
    static func preview(at now: Date, finalTemperature: Int = 92, custom: CoolantBadge? = nil) -> DashboardModel {
        let model = DashboardModel()
        model.previewUsesSamples = true
        if ProcessInfo.processInfo.arguments.contains("--outside-fixture-ecu") {
            try? model.drive.outside.previewECU(at: now)
        }
        if ProcessInfo.processInfo.arguments.contains("--outside-fixture") {
            model.drive.outside.preview = OutsideTemperature(celsius: -24, date: now - 600, source: .city, city: "Миасс")
        }
        if let custom {
            model.scale = CoolantScale.standard.editing(3, with: .init(40, custom)) ?? .standard
        }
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
