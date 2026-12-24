import CarGaugeCore
import Combine
import Foundation

@MainActor final class DriveMonitor: ObservableObject {
    @Published private(set) var readings: [DriveSignal: DriveReading] = [:]
    @Published private(set) var fuel: FuelRate?
    @Published private(set) var supported: [DriveSignal] = []
    @Published private(set) var storageError: String?
    @Published private(set) var automaticReport: DiagnosticReport?
    @Published var visibleSignals: Set<DriveSignal> {
        didSet { UserDefaults.standard.set(visibleSignals.map { Int($0.rawValue) }.sorted(), forKey: Self.signalsKey) }
    }

    let outside = OutsideMonitor()
    let archive: TelemetryArchive
    let health: VehicleHealthMonitor
    let service: VehicleServicePortal
    let isFixture: Bool
    private var liveOwner: UUID?
    private var cooldownOwner: UUID?
    private var cooldown = OptionalPollCooldown()
    private var plan = VehiclePollPlan()
    private var passportWindow = PassportPollWindow()
    private var linkRevision = UUID()
    private var fuelGate = FuelObservationGate()
    private var startTracker = EngineStartTracker()
    private var discovery = VehicleSupportDiscovery()
    private var budget = DrivePollBudget()
    private(set) var degradedSignals: Set<DriveSignal> = []
    private(set) var discoveryDegraded = false
    private var writeQueue = DriveHistoryQueue()
    private var historyWriter: Task<Void, Never>?
    private var lastCommittedTrip: (owner: UUID, id: Int64)?
    private var tripAcceptsFramesSince: Double = .infinity
    private var calibrationRead: Task<Void, Never>?
    private var automatic: DiagnosticSurvey?
    private var lastAutomatic: ContinuousClock.Instant?
    private var scheduledOnLink = false
    private var connectedAt: Date?
    private var lastVoltage: Double?
    private var currentCalibration: Double?
    private var lastThermalLevel: ThermalLevel?
    private static let signalsKey = "carGauge-visible-signals-v1"

    init() {
        #if DEBUG
        let testingFixture = ProcessInfo.processInfo.arguments.contains("--telemetry-history-fixture")
        #else
        let testingFixture = false
        #endif
        isFixture = testingFixture
        let location = testingFixture
            ? URL.temporaryDirectory.appending(path: "CarGauge-tests-\(UUID().uuidString)")
            : URL.applicationSupportDirectory.appending(path: "CarGauge")
        let store = TelemetryArchive(url: location.appending(path: "History.sqlite3"))
        archive = store
        health = VehicleHealthMonitor(archive: store)
        service = VehicleServicePortal(archive: store, testData: testingFixture)
        if let saved = UserDefaults.standard.array(forKey: Self.signalsKey) as? [Int] {
            visibleSignals = Set(saved.compactMap { UInt8(exactly: $0).flatMap(DriveSignal.init(rawValue:)) })
        } else {
            visibleSignals = []
        }
    }

    var targetProfileConfirmed: Bool { plan.isTargetProfile }

    var masks: [OBDSupportPage: String] {
        var result: [OBDSupportPage: String] = [:]
        for (page, base) in [(OBDSupportPage.pids01To20, UInt8(0)), (.pids21To40, UInt8(32)), (.pids41To60, UInt8(64))] {
            if let mask = plan.masks[base] { result[page] = String(format: "%08X", mask) }
        }
        return result
    }

    func didConnect(owner: UUID, at date: Date) async {
        liveOwner = owner
        linkRevision = UUID()
        passportWindow.resetLink()
        health.begin(owner: owner)
        if cooldownOwner != owner {
            cooldown = OptionalPollCooldown()
            discovery = VehicleSupportDiscovery()
            budget = DrivePollBudget()
            cooldownOwner = owner
        }
        plan = VehiclePollPlan()
        startTracker = EngineStartTracker()
        discovery.resetLink()
        discoveryDegraded = discovery.isDegraded
        degradedSignals = []
        lastCommittedTrip = nil
        tripAcceptsFramesSince = DriveClock.now
        supported = []
        fuelGate = FuelObservationGate()
        readings = [:]
        fuel = nil
        lastVoltage = nil
        connectedAt = date
        lastThermalLevel = nil
        automatic = nil
        scheduledOnLink = false
        // Storage startup can be slow. Never postpone the first coolant
        // request or assume a default calibration while the read is pending.
        calibrationRead?.cancel()
        currentCalibration = nil
        calibrationRead = Task {
            do {
                let calibration = try await archive.calibration()
                guard !Task.isCancelled, liveOwner == owner else { return }
                currentCalibration = calibration.factor
            } catch {
                if !Task.isCancelled, liveOwner == owner { storageError = error.localizedDescription }
            }
        }
    }

    func pollPeriod(inBackground: Bool) -> Double { budget.period(background: inBackground) }
    func observePrimaryDuration(_ elapsed: Double) { budget.observePrimary(elapsed) }
    var diagnosticReserve: Double { budget.diagnosticReserve }
    private var automaticDue: Bool {
        let interval: Duration = scheduledOnLink ? .seconds(15 * 60) : .seconds(60)
        return lastAutomatic.map { $0.duration(to: .now) >= interval } ?? true
    }
    func hasDiagnosticBudget(until deadline: Double) -> Bool {
        budget.canDiagnose(at: DriveClock.now, until: deadline)
    }
    func observeDiagnosticDuration(_ duration: Double) { budget.observeDiagnostic(duration) }

    func observeCoolant(owner: UUID, reading: DriveReading?, thresholds: ThermalThresholds) {
        guard liveOwner == owner, let reading else { return }
        health.observeCoolant(owner: owner, reading: reading, thresholds: thresholds)
    }

    func coolantMissing(owner: UUID, quality: DriveReading.Quality) {
        guard liveOwner == owner else { return }
        let point = DriveReading(signal: .coolant, value: nil, bytes: [], timestamp: .now,
                                 monotonic: DriveClock.now, quality: quality)
        passportWindow.resetLink()
        readings[.coolant] = point
        fuel = nil
        let gap = TripFrame(timestamp: point.timestamp, monotonic: point.monotonic,
                            readings: [point], rpm: nil, speed: nil, fuel: nil)
        enqueue(.frame(owner, gap, nil))
    }

    func shouldReadVoltage(at time: Double) -> Bool {
        budget.needsVoltage(at: time, lastResponse: lastVoltage)
    }

    func settingCalibration(_ calibration: FuelCalibrationState) {
        calibrationRead?.cancel()
        currentCalibration = calibration.factor
    }

    func capture(owner: UUID, client: ELM327Client, background: Bool, thermal: ThermalLevel,
                 thresholds: ThermalThresholds, engineStopped: Bool,
                 allowBackgroundDiscovery: Bool, nextCoolantAt: Double,
                 onDisplayFuel: (CarPlayFuelReading?) -> Void) async throws {
        guard liveOwner == owner else { return }
        var batch = Array(client.latestDriveReadings.values)
        let primaryCoolant = client.latestDriveReadings[.coolant]
        batch.removeAll { $0.signal == .rpm && $0.monotonic < (primaryCoolant?.monotonic ?? .infinity) }
        if !batch.contains(where: { $0.signal == .rpm }) {
            batch.append(DriveReading(signal: .rpm, value: nil, bytes: [], timestamp: .now,
                                      monotonic: DriveClock.now, quality: .noData))
        }
        var updatedReadings = readings
        for item in batch { updatedReadings[item.signal] = item }
        if updatedReadings[.rpm]?.isFresh(at: DriveClock.now, within: DriveSignal.rpm.pollDeadline) != true
            || (updatedReadings[.rpm]?.value ?? 0) <= 0 { fuel = nil }
        if let voltage = batch.first(where: {
            ($0.signal == .ecuVoltage || $0.signal == .adapterVoltage) && $0.quality == .received
        }) {
            lastVoltage = voltage.monotonic
        }

        let extrasDeadline = budget.extrasDeadline(nextCoolantAt: nextCoolantAt, rpm: updatedReadings[.rpm])
        var linkFailure: Error?
        var optionalCommand: String?
        var pending = Set<DriveSignal>()
        var inFlight: (DriveSignal, Double)?
        do {
            if !engineStopped, (!background || allowBackgroundDiscovery),
               let page = discovery.due(at: DriveClock.now),
               budget.canProbe(at: DriveClock.now, until: extrasDeadline) {
                optionalCommand = page.rawValue
                let started = DriveClock.now
                do {
                    let result = try await client.probeSupport(page)
                    guard liveOwner == owner else { return }
                    budget.observeSupport(DriveClock.now - started)
                    if let result {
                        plan.record(page: page, bits: result.bits)
                        discovery.completed(page, hasMore: result.bits & 1 != 0)
                        supported = DriveSignal.allCases.filter(plan.supports)
                    } else {
                        discovery.failed(page, at: DriveClock.now)
                    }
                } catch {
                    if liveOwner == owner, !Task.isCancelled { discovery.failed(page, at: DriveClock.now) }
                    throw error
                }
            }
            let started = DriveClock.now
            var suppressed = Set(DriveSignal.allCases.filter { !cooldown.allows($0.command, at: started) })
            if outside.mode == .off { suppressed.insert(.ambient) }
            let secondaryDeadline = budget.secondaryDeadline(at: started, until: extrasDeadline,
                diagnosticPending: !background && !engineStopped && (automatic != nil || automaticDue))
            let requests = engineStopped ? [] : plan.next(at: started, background: background, excluding: suppressed,
                                                          timeBudget: max(0, secondaryDeadline - started))
            pending = Set(requests)
            for signal in requests {
                pending.remove(signal)
                guard plan.expectedCost(for: signal) <= secondaryDeadline - DriveClock.now else {
                    plan.deferPlanned(signal)
                    continue
                }
                optionalCommand = signal.command
                let requestTime = DriveClock.now
                plan.started(signal, at: requestTime)
                inFlight = (signal, requestTime)
                let reading = try await client.readDriveSignal(signal)
                guard liveOwner == owner else { return }
                let elapsed = DriveClock.now - requestTime
                plan.observedCost(elapsed, for: signal)
                plan.completed(signal, at: reading.monotonic, received: reading.quality == .received)
                inFlight = nil
                budget.observeSecondary(elapsed)
                batch.append(reading)
                updatedReadings[signal] = reading
            }
        } catch {
            if error as? OBDError == .timeout, inFlight != nil, let command = optionalCommand, liveOwner == owner {
                cooldown.timedOut(command, at: DriveClock.now)
            }
            linkFailure = error
        }
        try Task.checkCancellation()
        guard liveOwner == owner else { return }

        let now = DriveClock.now
        if let (signal, started) = inFlight {
            plan.observedCost(now - started, for: signal)
            plan.completed(signal, at: now, received: false)
            if signal == .ambient || signal == .intake {
                let failure = DriveReading(signal: signal, value: nil, bytes: [], timestamp: .now,
                                           monotonic: now, quality: linkFailure as? OBDError == .timeout ? .timeout : .linkFailure)
                batch.append(failure)
                updatedReadings[signal] = failure
            }
        }
        for signal in pending { plan.deferPlanned(signal) }
        plan.refreshFreshness(at: now, background: background)
        degradedSignals = plan.overdue
        discoveryDegraded = discovery.isDegraded
        let rpm = batch.first { $0.isCurrentRPM(after: primaryCoolant, at: now) }
        let speed = batch.first { $0.signal == .speed && $0.quality == .received }
        let runtime = batch.first { $0.signal == .runTime }
        let reset = startTracker.update(runtime: runtime, rpm: rpm, at: now)
        if let optional = passportWindow.take(at: now, inputs: updatedReadings, frame: batch,
                                              reset: reset || engineStopped || linkFailure != nil) {
            batch.append(optional)
            updatedReadings[optional.signal] = optional
        }
        readings = updatedReadings
        if reset || rpm?.value == 0 { fuelGate.engineBoundary(at: now) }
        if reset {
            lastCommittedTrip = nil
            tripAcceptsFramesSince = now
            outside.resetTrip()
            enqueue(.boundary(owner, "runtime_reset", true))
        }
        let estimate = linkFailure == nil ? fuelGate.update(readings, now: now,
            profile: plan.isTargetProfile, lambdaRequired: plan.supports(.commandedLambda),
            calibration: currentCalibration) : nil
        fuel = estimate
        onDisplayFuel(CarPlayFuelReading.display(rate: estimate, speed: readings[.speed],
                                                 at: .now, monotonic: now))

        // Retain the history integration contract while refreshing the display
        // from the same model if its latest inputs are still eligible.
        let volumeRate = batch.contains { $0.signal == .map && $0.quality == .received } ? estimate : nil
        let stamp = Date()
        let outsideValue = outside.observe(batch.last { $0.signal == .ambient },
                                           support: plan.masks[0x40].map { _ in plan.supports(.ambient) },
                                           now: stamp, tick: now, inlet: batch.last { $0.signal == .intake })
        var frame = TripFrame(timestamp: stamp, monotonic: now, readings: batch, rpm: rpm?.value,
                              speed: speed?.isFresh(at: now, within: 3) == true ? speed?.value : nil,
                              fuel: volumeRate, estimatedEngineStart: startTracker.estimate, connectedAt: connectedAt)
        frame.outside = outsideValue
        if outside.collectWeather { frame.outsideWeather = outside.weather }
        var diagnostics = readings
        if outsideValue?.checkedECU != true || diagnostics[.ambient]?.timestamp != outsideValue?.date {
            diagnostics.removeValue(forKey: .ambient)
        }
        health.evaluate(owner: owner, readings: diagnostics, telemetry: frame,
                        tripID: lastCommittedTrip.flatMap { $0.owner == owner ? $0.id : nil },
                        thresholds: thresholds)
        let changedThermal = thermal != lastThermalLevel && (thermal != .normal || lastThermalLevel != nil)
        lastThermalLevel = thermal
        enqueue(.frame(owner, frame, changedThermal ? thermal : nil))
        if let linkFailure { throw linkFailure }
    }

    /// Called only after the dashboard, fuel gate, recorder and ActivityKit have
    /// consumed the primary frame. A reconnect always discards pending evidence.
    func collectBackgroundObservation(owner: UUID, client: ELM327Client, nextCoolantAt: Double) async throws {
        guard liveOwner == owner, !Task.isCancelled else { return }
        let revision = linkRevision
        let now = DriveClock.now
        let limit = budget.extrasDeadline(nextCoolantAt: nextCoolantAt, rpm: readings[.rpm])
        guard let signal = passportWindow.next(at: now, until: limit, plan: plan,
                                                budget: budget, inputs: readings) else { return }
        do {
            let reply = try await client.readDriveSignal(signal)
            guard liveOwner == owner, linkRevision == revision, !Task.isCancelled else { return }
            passportWindow.finish(reply, started: now, until: limit)
        } catch {
            if liveOwner == owner, linkRevision == revision, !Task.isCancelled {
                passportWindow.interrupted(at: DriveClock.now)
                cooldown.timedOut(signal.command, at: DriveClock.now)
            }
            throw error
        }
    }

    func captureInterruptedPrimary(owner: UUID, client: ELM327Client) async {
        guard liveOwner == owner, let temperature = client.latestDriveReadings[.coolant] else { return }
        let rpm = client.latestDriveReadings[.rpm].flatMap {
            $0.isCurrentRPM(after: temperature, at: DriveClock.now) ? $0 : nil
        }
        let last = rpm ?? temperature
        let frame = TripFrame(timestamp: last.timestamp, monotonic: last.monotonic,
                              readings: [temperature, rpm].compactMap { $0 }, rpm: rpm?.value, speed: nil, fuel: nil)
        enqueue(.frame(owner, frame, nil))
    }

    private func enqueue(_ next: DriveHistoryQueue.Write) {
        if !writeQueue.append(next) {
            storageError = "Архив отстаёт. Часть истории пропущена."
        }
        guard historyWriter == nil else { return }
        historyWriter = Task { await drainHistory() }
    }

    private func drainHistory() async {
        defer { historyWriter = nil }
        while let item = writeQueue.pop() {
            do {
                switch item {
                case .frame(let owner, let frame, let thermal):
                    let trip = try await archive.record(owner: owner, frame: frame)
                    if liveOwner == owner, frame.monotonic >= tripAcceptsFramesSince {
                        lastCommittedTrip = frame.rpm == 0 ? nil : trip.map { (owner, $0) }
                    }
                    if let thermal {
                        try await archive.addEvent(kind: "temperature_state", payload: thermal.rawValue, owner: owner)
                    }
                case .boundary(let owner, let reason, let mayResume):
                    if lastCommittedTrip?.owner == owner { lastCommittedTrip = nil }
                    try await archive.end(owner: owner, reason: reason, mayResume: mayResume)
                    if !mayResume { await service.refresh() }
                case .diagnostic(let owner, let report):
                    await store(report, kind: "automatic_dtc", owner: owner)
                }
            } catch {
                storageError = error.localizedDescription
            }
        }
    }

    func advanceDiagnostics(owner: UUID, client: ELM327Client, adapter: String?, firstObservation: Date?,
                            source: DataSource) async throws {
        guard liveOwner == owner else { return }
        if automatic == nil {
            guard automaticDue else { return }
            lastAutomatic = .now
            scheduledOnLink = true
            automatic = DiagnosticSurvey(firstObservedCoolantAt: firstObservation, adapterName: adapter,
                                         adapterIdentification: client.adapterIdentification, source: source, scope: .codesOnly)
        }
        guard let survey = automatic else { return }
        do {
            try await survey.performNext(with: client)
        } catch {
            if liveOwner == owner { await finalizeAutomatic(survey, owner: owner) }
            throw error
        }
        if liveOwner == owner, survey.report.state != .running { await finalizeAutomatic(survey, owner: owner) }
    }

    private func finalizeAutomatic(_ survey: DiagnosticSurvey, owner: UUID) async {
        if liveOwner == owner { automatic = nil }
        enqueue(.diagnostic(owner, survey.report))
        if liveOwner == owner || liveOwner == nil { automaticReport = survey.report }
    }

    func saveManual(_ report: DiagnosticReport, owner: UUID?) async {
        guard report.source == "vehicle" else { return }
        await store(report, kind: "manual_survey", owner: owner)
    }

    private func store(_ report: DiagnosticReport, kind: String, owner: UUID? = nil) async {
        do {
            try await archive.saveDiagnostic(report, owner: owner)
            await health.recordedScan(report, owner: owner)
            let json = try report.json(includeRaw: true)
            var summary: String?
            if kind == "automatic_dtc" {
                let statuses = DiagnosticCodeStatus.allCases.map { status in
                    let group = report.codes.first { $0.status == status }
                    let codes = group.map { Array(Set($0.replyGroups.flatMap { $0 })).sorted() }
                    let state = codes.map { $0.isEmpty ? "в ответе кодов нет" : $0.joined(separator: ", ") }
                        ?? "нет достоверного ответа"
                    return "\(status.title) · \(state)"
                }.joined(separator: "\n")
                let date = report.startedAt.formatted(date: .abbreviated, time: .shortened)
                summary = "\(date)\n\(statuses)"
            }
            try await archive.addEvent(kind: kind, payload: String(decoding: json, as: UTF8.self), timestamp: report.startedAt,
                                       owner: owner, summary: summary)
        } catch {
            storageError = error.localizedDescription
        }
    }

    func lose(owner: UUID, reason: String, mayResume: Bool = false) async {
        guard liveOwner == owner else {
            if !mayResume { enqueue(.boundary(owner, reason, false)) }
            return
        }
        liveOwner = nil
        passportWindow.resetLink()
        outside.disconnect()
        tripAcceptsFramesSince = .infinity
        calibrationRead?.cancel()
        fuelGate = FuelObservationGate()
        readings = [:]
        fuel = nil
        let interrupted = automatic
        automatic = nil
        health.interrupt(owner: owner)
        if let survey = interrupted {
            survey.interrupt(reason)
            await finalizeAutomatic(survey, owner: owner)
        }
        enqueue(.boundary(owner, reason, mayResume))
    }
}
