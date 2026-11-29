import CarGaugeCore
import Combine
import Foundation

@MainActor final class DriveMonitor: ObservableObject {
    @Published private(set) var readings: [DriveSignal: DriveReading] = [:]
    @Published private(set) var fuel: FuelEvaluation?
    private var fuelJournal = FuelDiagnosticJournal()
    private var fuelModel = FuelModelSession()
    @Published private(set) var supported: [DriveSignal] = []
    @Published private(set) var storageError: String?
    @Published private(set) var automaticReport: DiagnosticReport?
    @Published var visibleSignals: Set<DriveSignal> {
        didSet { UserDefaults.standard.set(visibleSignals.map { Int($0.rawValue) }.sorted(), forKey: Self.signalsKey) }
    }

    let archive: TelemetryArchive
    let health: VehicleHealthMonitor
    let service: VehicleServicePortal
    let isFixture: Bool
    private var liveOwner: UUID?
    private var cooldownOwner: UUID?
    private var cooldown = OptionalPollCooldown()
    private var plan = VehiclePollPlan()
    private var startTracker = EngineStartTracker()
    private var discovery = VehicleSupportDiscovery()
    @Published private(set) var degradedSignals: Set<DriveSignal> = []
    @Published private(set) var discoveryDegraded = false
    @Published private(set) var connectionProfile: VehicleConnectionProfile?
    @Published private var confirmedConnection = UserDefaults.standard.data(forKey: "confirmedVehicleConnection")
        .flatMap { try? JSONDecoder().decode(VehicleConnectionProfile.self, from: $0) }
    private var adapterID: UUID?
    private var writeQueue: [DriveWrite] = []
    private var historyWriter: Task<Void, Never>?
    private var lastCommittedTrip: (owner: UUID, id: Int64)?
    private var droppedFrame: (owner: UUID, monotonic: Double)?
    private var lastDiagnosticCost = 0.20
    private var lastSupportCost = 0.20
    private var primaryCost = 0.30
    private var otherWireCost = 0.18

    private enum DriveWrite {
        case frame(UUID, TripFrame, FuelDiagnostic?, ThermalLevel?)
        case boundary(UUID, String, Bool, FuelDiagnostic?)
    }
    private var automatic: DiagnosticSurvey?
    private var lastAutomatic: ContinuousClock.Instant?
    private var scheduledOnLink = false
    private var connectedAt: Date?
    private var lastVoltage: Double?
    private var currentCalibration: Double { service.calibrationFactor ?? 1 }
    private var lastThermalLevel: ThermalLevel?
    private static let signalsKey = "carGauge-visible-signals-v1"

    init() {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        let testingFixture = arguments.contains("--telemetry-history-fixture")
            || arguments.contains("--offline-usability-fixture") || arguments.contains("--empty-usability-fixture")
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
            visibleSignals = [.speed]
        }
    }

    #if DEBUG
    private var seededUsabilityFixture = false
    private(set) static var capturedFixtureFrames: Int = 0

    func seedUsabilityFixture() async {
        guard ProcessInfo.processInfo.arguments.contains("--offline-usability-fixture"),
              !seededUsabilityFixture else { return }
        seededUsabilityFixture = true
        let owner = UUID()
        let start = Date.now.addingTimeInterval(-7200)
        for i in 0...60 {
            let date = start.addingTimeInterval(Double(i))
            let reading = DriveReading(signal: .coolant, value: 90, bytes: [130], timestamp: date, monotonic: Double(i))
            _ = try? await archive.record(owner: owner, frame: .init(timestamp: date, monotonic: Double(i),
                readings: [reading], rpm: 1700, speed: 44, fuel: nil))
        }
        try? await archive.end(owner: owner, reason: "engine_stopped")
        let reading = MaintenanceOdometer(date: start, odometer: .init(123_456))
        _ = try? await archive.applyMaintenance(.saveOdometer(reading))
        _ = try? await archive.applyMaintenance(.saveRecord(.init(date: .init(start), work: [
            .init(componentID: "engine-oil"), .init(componentID: "oil-filter")
        ])))
        let report = DiagnosticReport.usabilityFixture(at: start)
        try? await archive.saveDiagnostic(report)
        await health.recordedScan(report, owner: owner)
        await service.refresh()
    }
    #endif

    var targetProfileConfirmed: Bool {
        isFixture ? plan.isTargetProfile : confirmedVehicleProfile != nil
    }

    var confirmedVehicleProfile: VehicleProfile? {
        guard let connectionProfile, confirmedConnection == connectionProfile else { return nil }
        return connectionProfile.profile
    }

    func confirmVehicleProfile(_ confirmed: Bool) {
        guard !confirmed || connectionProfile != nil else { return }
        confirmedConnection = confirmed ? connectionProfile : nil
        let stored = confirmedConnection.flatMap { try? JSONEncoder().encode($0) }
        UserDefaults.standard.set(stored, forKey: "confirmedVehicleConnection")
    }

    var masks: [OBDSupportPage: String] {
        var result: [OBDSupportPage: String] = [:]
        for (page, base) in [(OBDSupportPage.pids01To20, UInt8(0)), (.pids21To40, UInt8(32)), (.pids41To60, UInt8(64))] {
            if let mask = plan.masks[base] { result[page] = String(format: "%08X", mask) }
        }
        return result
    }

    func didConnect(owner: UUID, at date: Date, adapterID: UUID?) {
        liveOwner = owner
        let sameSource = cooldownOwner == owner && self.adapterID == adapterID
        self.adapterID = adapterID
        connectionProfile = nil
        health.begin(owner: owner)
        if cooldownOwner != owner {
            cooldown = OptionalPollCooldown()
            discovery = VehicleSupportDiscovery()
            cooldownOwner = owner
        }
        plan = VehiclePollPlan()
        fuelModel = FuelModelSession()
        if sameSource { startTracker.interruptLink() }
        else { startTracker = EngineStartTracker() }
        discovery.resetLink()
        discoveryDegraded = false
        degradedSignals = []
        supported = []
        readings = [:]
        fuel = nil
        lastVoltage = nil
        connectedAt = date
        lastThermalLevel = nil
        automatic = nil
        scheduledOnLink = false
        Task {
            do {
                let calibration = try await archive.calibration()
                if liveOwner == owner { service.adoptCalibration(calibration) }
            } catch {
                if liveOwner == owner { storageError = error.localizedDescription }
            }
        }
    }

    func pollPeriod(inBackground: Bool) -> Double {
        // Allow a slower adapter a larger turn without extending coolant to
        // its five-second presentation expiry. Under load expose missed deadlines.
        min(3.5, max(inBackground ? 2 : 1, primaryCost + otherWireCost * 3 + 0.08))
    }

    func observePrimaryDuration(_ elapsed: Double) {
        primaryCost = 0.70 * primaryCost + 0.30 * max(0.08, min(elapsed, 3))
    }

    func observeCoolant(owner: UUID, reading: DriveReading?, thresholds: ThermalThresholds) {
        guard liveOwner == owner, let reading else { return }
        health.observeCoolant(owner: owner, reading: reading, thresholds: thresholds)
    }

    func shouldReadVoltage(at time: Double) -> Bool {
        guard let lastVoltage else { return true }
        return time - lastVoltage >= 4
    }

    func settingCalibration(_ calibration: FuelCalibrationState) { service.adoptCalibration(calibration) }

    func capture(owner: UUID, client: ELM327Client, background: Bool, thermal: ThermalLevel,
                 thresholds: ThermalThresholds, nextCoolantAt: Double) async throws {
        guard liveOwner == owner else { return }
        var batch = Array(client.latestDriveReadings.values)
        if client.latestDriveReadings[.rpm] == nil {
            batch.append(DriveReading(signal: .rpm, value: nil, bytes: [], timestamp: .now,
                                      monotonic: DriveClock.now, quality: .noData))
        }
        var updatedReadings = readings
        for item in batch { updatedReadings[item.signal] = item }
        if let voltage = batch.first(where: { $0.signal == .ecuVoltage || $0.signal == .adapterVoltage }) {
            lastVoltage = voltage.monotonic
        }

        var linkFailure: Error?
        var optionalCommand: String?
        var pending = Set<DriveSignal>()
        var inFlight: (DriveSignal, Double)?
        do {
            if !background, let page = discovery.due(at: DriveClock.now),
               nextCoolantAt - DriveClock.now >= lastSupportCost {
                optionalCommand = page.rawValue
                let started = DriveClock.now
                do {
                    let result = try await client.probeSupport(page)
                    guard liveOwner == owner else { return }
                    lastSupportCost = Self.boundedCost(DriveClock.now - started)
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
            discoveryDegraded = discovery.isDegraded
            let started = DriveClock.now
            let suppressed = Set(DriveSignal.allCases.filter { !cooldown.allows($0.command, at: started) })
            let requests = plan.next(at: started, background: background, excluding: suppressed,
                                     timeBudget: max(0, nextCoolantAt - started))
            pending = Set(requests)
            for signal in requests {
                pending.remove(signal)
                guard plan.expectedCost(for: signal) <= nextCoolantAt - DriveClock.now else {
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
                otherWireCost = 0.7 * otherWireCost + 0.3 * Self.boundedCost(elapsed)
                batch.append(reading)
                updatedReadings[signal] = reading
            }
        } catch {
            if error as? OBDError == .timeout, let command = optionalCommand, liveOwner == owner {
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
        }
        for signal in pending { plan.deferPlanned(signal) }
        plan.refreshFreshness(at: now, background: background)
        degradedSignals = plan.overdue
        let linkProfile = VehicleConnectionProfile(profile: .elantraHD2011G4FCManual, adapterID: adapterID,
                                                  protocolID: client.protocolID, masks: plan.masks)
        if connectionProfile != linkProfile { connectionProfile = linkProfile }
        let rpm = batch.first { $0.signal == .rpm && $0.isFresh(at: now, within: 3) }
        let speed = batch.first { $0.signal == .speed && $0.quality == .received }
        let runtime = batch.first { $0.signal == .runTime }
        if startTracker.update(runtime: runtime, rpm: rpm, at: now) {
            enqueue(.boundary(owner, "runtime_reset", true, nil))
        }
        let failure: FuelRejection? = linkFailure.map { ($0 as? OBDError) == .timeout ? .replyTimeout : .linkLost }
        let evaluation = fuelModel.evaluate(readings: updatedReadings, at: now,
                                               targetProfile: targetProfileConfirmed, calibration: currentCalibration,
                                               linkFailure: failure, previousReadings: readings,
                                               commandedLambdaAvailable: plan.supports(.commandedLambda))
        readings = updatedReadings
        fuel = evaluation
        #if DEBUG
        if isFixture { Self.capturedFixtureFrames += 1 }
        #endif
        let diagnostic = fuelJournal.observe(evaluation, at: .now, monotonic: now, background: background,
                                             command: failure == nil ? nil : optionalCommand)

        let frame = TripFrame(timestamp: .now, monotonic: now, readings: batch, rpm: rpm?.value,
                              speed: speed?.isFresh(at: now, within: 3) == true ? speed?.value : nil,
                              fuel: evaluation.rate, estimatedEngineStart: startTracker.estimate, connectedAt: connectedAt,
                              fuelSpeedCoherent: evaluation.coherentSpeed != nil,
                              allowsPriorFuelWindow: evaluation.allowsPriorFuelWindow)
        health.evaluate(owner: owner, readings: readings, telemetry: frame,
                        tripID: lastCommittedTrip.flatMap { $0.owner == owner ? $0.id : nil },
                        thresholds: thresholds)
        let changedThermal = thermal != lastThermalLevel && (thermal != .normal || lastThermalLevel != nil)
        lastThermalLevel = thermal
        enqueue(.frame(owner, frame, diagnostic, changedThermal ? thermal : nil))
        if let linkFailure { throw linkFailure }
    }

    func captureInterruptedPrimary(owner: UUID, client: ELM327Client) {
        guard liveOwner == owner, let temperature = client.latestDriveReadings[.coolant] else { return }
        let frame = TripFrame(timestamp: temperature.timestamp, monotonic: temperature.monotonic,
                              readings: [temperature], rpm: nil, speed: nil, fuel: nil)
        enqueue(.frame(owner, frame, nil, nil))
    }

    private func enqueue(_ next: DriveWrite) {
        if writeQueue.count >= 32 {
            switch next {
            case .frame(let owner, let frame, _, _):
                if droppedFrame?.owner != owner { droppedFrame = (owner, frame.monotonic) }
                storageError = "Архив отстаёт. Часть истории пропущена."
                return
            case .boundary:
                // Preserve lifecycle boundaries ahead of low-priority frame history.
                if let index = writeQueue.lastIndex(where: { item in
                    if case .frame = item { return true }
                    return false
                }), case .frame(let owner, let frame, _, _) = writeQueue.remove(at: index) {
                    droppedFrame = (owner, frame.monotonic)
                } else {
                    storageError = "Не удалось записать границу сеанса."
                    return
                }
            }
        }
        writeQueue.append(next)
        guard historyWriter == nil else { return }
        historyWriter = Task { await drainHistory() }
    }

    private func drainHistory() async {
        defer { historyWriter = nil }
        while !writeQueue.isEmpty {
            let item = writeQueue.removeFirst()
            do {
                switch item {
                case .frame(let owner, let frame, let diagnostic, let thermal):
                    if let drop = droppedFrame, drop.owner == owner, frame.monotonic > drop.monotonic {
                        try await archive.end(owner: owner, reason: "storage_interrupted", mayResume: true)
                        droppedFrame = nil
                    }
                    let trip = try await archive.record(owner: owner, frame: frame)
                    lastCommittedTrip = trip.map { (owner, $0) }
                    if let diagnostic { try await archive.saveFuelDiagnostic(diagnostic, owner: owner) }
                    if let thermal {
                        try await archive.addEvent(kind: "temperature_state", payload: thermal.rawValue, owner: owner)
                    }
                case .boundary(let owner, let reason, let mayResume, let diagnostic):
                    let dropped = droppedFrame?.owner == owner
                    if dropped { droppedFrame = nil }
                    if lastCommittedTrip?.owner == owner { lastCommittedTrip = nil }
                    try await archive.end(owner: owner, reason: dropped ? "storage_interrupted" : reason, mayResume: mayResume)
                    if let diagnostic { try await archive.saveFuelDiagnostic(diagnostic, owner: owner) }
                    if !mayResume {
                        Task {
                            await service.updateFuelEstimate()
                            await service.refresh()
                        }
                    }
                }
                if droppedFrame == nil { storageError = nil }
            } catch {
                storageError = error.localizedDescription
            }
        }
    }

    private static func boundedCost(_ observed: Double) -> Double { max(0.08, min(observed, 2)) }

    func hasDiagnosticBudget(until deadline: Double) -> Bool {
        deadline - DriveClock.now >= lastDiagnosticCost
    }

    func observeDiagnosticDuration(_ duration: Double) {
        lastDiagnosticCost = 0.7 * lastDiagnosticCost + 0.3 * Self.boundedCost(duration)
    }

    func advanceDiagnostics(owner: UUID, client: ELM327Client, adapter: String?, firstObservation: Date?,
                            source: DataSource, nextCoolantAt: Double) async throws {
        guard liveOwner == owner, hasDiagnosticBudget(until: nextCoolantAt) else { return }
        if automatic == nil {
            let interval: Duration = scheduledOnLink ? .seconds(15 * 60) : .seconds(60)
            guard lastAutomatic.map({ $0.duration(to: .now) >= interval }) ?? true else { return }
            lastAutomatic = .now
            scheduledOnLink = true
            automatic = DiagnosticSurvey(firstObservedCoolantAt: firstObservation, adapterName: adapter,
                                         adapterIdentification: client.adapterIdentification, source: source, scope: .codesOnly, profile: confirmedVehicleProfile)
        }
        guard let survey = automatic else { return }
        let started = DriveClock.now
        defer { observeDiagnosticDuration(DriveClock.now - started) }
        do {
            try await survey.performNext(with: client)
        } catch {
            if liveOwner == owner { finalizeAutomatic(survey, owner: owner) }
            throw error
        }
        if liveOwner == owner, survey.report.state != .running { finalizeAutomatic(survey, owner: owner) }
    }

    private func finalizeAutomatic(_ survey: DiagnosticSurvey, owner: UUID) {
        if liveOwner == owner { automatic = nil }
        let report = survey.report
        if liveOwner == owner || liveOwner == nil { automaticReport = report }
        Task { await store(report, kind: "automatic_dtc", owner: owner) }
    }

    func saveManual(_ report: DiagnosticReport, owner: UUID?) async -> Bool {
        guard report.source == "vehicle" else { return false }
        return await store(report, kind: "manual_survey", owner: owner)
    }

    @discardableResult private func store(_ report: DiagnosticReport, kind: String, owner: UUID? = nil) async -> Bool {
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
            return true
        } catch {
            storageError = error.localizedDescription
            return false
        }
    }

    func lose(owner: UUID, reason: String, mayResume: Bool = false,
              linkError: Error? = nil, failedCommand: String? = nil, background: Bool = false) async {
        guard liveOwner == owner else {
            if !mayResume { enqueue(.boundary(owner, reason, false, nil)) }
            return
        }
        let diagnostic: FuelDiagnostic?
        if let linkError, fuel?.reason != .replyTimeout, fuel?.reason != .linkLost {
            let now = DriveClock.now
            let cause: FuelRejection = (linkError as? OBDError) == .timeout || linkError is SupplementaryTimeout
                ? .replyTimeout : .linkLost
            let evaluation = SpeedDensity.evaluate(readings: readings, at: now,
                targetProfile: targetProfileConfirmed, linkFailure: cause)
            diagnostic = fuelJournal.observe(evaluation, at: .now, monotonic: now, background: background, command: failedCommand)
        } else {
            diagnostic = nil
        }
        liveOwner = nil
        connectionProfile = nil
        readings = [:]
        fuel = nil
        let interrupted = automatic
        automatic = nil
        enqueue(.boundary(owner, reason, mayResume, diagnostic))
        health.interrupt(owner: owner)
        if let survey = interrupted {
            survey.interrupt(reason)
            finalizeAutomatic(survey, owner: owner)
        }
    }
}
