// The iOS 26 SDK leaves Activity's async methods unannotated. This class owns the handles on MainActor.
@preconcurrency import ActivityKit
import CarGaugeCore
import Foundation
import WidgetKit

@MainActor final class TelemetryPresentation {
    private var activity: Activity<CarGaugeAttributes>?
    private var lifecycle: Task<Void, Never>?
    private var lifecycleID: UUID?
    private var generation = 0
    private var startGate = CarPlayActivityStartGate()
    private var deferredStartCompletion: (@MainActor (Error?) -> Void)?
    private var pendingUpdateID: UUID?
    private var buffer = CarPlayActivityBuffer()
    private var clock = CarPlayPublicationClock()
    private var publications = CarPlayPublicationSequence()
    private var linkIsInterrupted = true
    private var bleStatus = "Нет связи"
    private var obdStatus = "Нет данных"
    private var lastLevel: ThermalLevel = .normal
    private var stateObserver: Task<Void, Never>?
    enum Event { case started, submitting, updateReturned, stale, systemStale, ended, observedEnd, dismissed }
    var measurementSession = UUID()
    var onEvent: ((Event, UInt64, UUID, Date?) -> Void)?
    // Take the badge and alert together, on the same real sample.
    private var badge: CoolantBadge?
    weak var outside: OutsideMonitor?
    private var lastOutside: OutsideTemperature?
    var showsDiagnostics = false {
        didSet { if oldValue != showsDiagnostics { publishActivityIfDue(force: true) } }
    }
    private var lastWidgetAttempt: Date?
    private var lastWidgetReload: Date?
    private var lastPublishedLevel: ThermalLevel?
    private var lastPublishedSource: DataSource?
    var isForeground = false
    var groupIsAvailable: Bool { WidgetSnapshotStore.containerIsAvailable }

    var hasActivity: Bool {
        deferredStartCompletion != nil || hasActiveHandle
    }

    var hasActiveHandle: Bool { activity?.activityState == .active || activity?.activityState == .stale }

    func setLinkStatus(ble: String, obd: String) {
        bleStatus = ble
        obdStatus = obd
    }

    private static let bindingKey = "carGauge.activityBinding"
    func bindActivity(to adapter: UUID?) {
        guard let adapter, let activity, activity.attributes.source == .vehicle else { return }
        UserDefaults.standard.set([adapter.uuidString, activity.id], forKey: Self.bindingKey)
    }

    func cleanUpPreviousRun(recovering plan: AdapterStandby?, verified: UUID?) {
        generation += 1
        pendingUpdateID = nil
        activity = nil
        stateObserver?.cancel()
        stateObserver = nil
        clock.resetSpacing()
        cancelDeferredStart()
        let previous = Activity<CarGaugeAttributes>.activities
        let binding = UserDefaults.standard.stringArray(forKey: Self.bindingKey)
        if let plan, let prior = previous.first(where: { handle in
            guard handle.attributes.source == .vehicle, handle.activityState == .active || handle.activityState == .stale else { return false }
            return plan.canReattachCard(verified: verified, binding: binding, handleID: handle.id,
                                        sampleDate: handle.content.state.sampleDate, at: .now)
        }) {
            activity = prior
            observe(prior)
            publishActivityIfDue(force: true) // stale until a new 0105 arrives
        }
        let keep = activity?.id
        enqueue {
            for item in previous where item.id != keep { await item.end(nil, dismissalPolicy: .immediate) }
        }
        clearWidget()
    }

    func startActivity(source: DataSource,
                       latestSample: @escaping @MainActor () -> (Reading, ThermalLevel, CoolantBadge?)?,
                       onDeferredResult: @escaping @MainActor (Error?) -> Void) throws {
        guard isForeground else { throw PresentationError.needsForeground }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { throw PresentationError.activitiesDisabled }
        guard startGate.reserve(hasActiveHandle: hasActiveHandle) else { return }

        let session = generation
        if lifecycle == nil {
            defer { startGate.release() }
            guard let (coolant, level, badge) = latestSample(), coolant.isFresh(at: Date()) else {
                throw PresentationError.noFreshData
            }
            try request(source: source, coolant: coolant, level: level, badge: badge)
        } else {
            // Wait for the previous Activity to finish before requesting another one.
            deferredStartCompletion = onDeferredResult
            enqueue { [weak self] in
                guard let self, self.generation == session, let completion = self.deferredStartCompletion else { return }
                self.deferredStartCompletion = nil
                defer { self.startGate.release() }
                do {
                    guard self.isForeground else { throw PresentationError.needsForeground }
                    guard ActivityAuthorizationInfo().areActivitiesEnabled else { throw PresentationError.activitiesDisabled }
                    guard let (coolant, level, badge) = latestSample(), coolant.isFresh(at: Date()) else {
                        throw PresentationError.noFreshData
                    }
                    try self.request(source: source, coolant: coolant, level: level, badge: badge)
                    completion(nil)
                } catch { completion(error) }
            }
        }
    }

    var canRequestFromSystemControl: Bool { lifecycle == nil && !hasActivity }

    static func controlFailureReason(_ error: Error) -> CarPlayDiagnosticJournal.Reason {
        if case .visibility? = error as? ActivityAuthorizationError { return .activityVisibility }
        if case .activitiesDisabled? = error as? PresentationError { return .denied }
        return .unknown
    }

    func requestFromSystemControl(coolant: Reading, level: ThermalLevel, badge: CoolantBadge?) throws {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { throw PresentationError.activitiesDisabled }
        guard coolant.isFresh(at: .now) else { throw PresentationError.noFreshData }
        guard canRequestFromSystemControl, startGate.reserve(hasActiveHandle: hasActiveHandle) else {
            throw PresentationError.interrupted
        }
        defer { startGate.release() }
        try request(source: .vehicle, coolant: coolant, level: level, badge: badge)
    }

    func endActivity() {
        generation += 1
        pendingUpdateID = nil
        let old = activity
        if old != nil { UserDefaults.standard.removeObject(forKey: Self.bindingKey) }
        activity = nil
        stateObserver?.cancel()
        stateObserver = nil
        clock.resetSpacing()
        cancelDeferredStart()
        if let old {
            let notify = onEvent
            let publication = publications.current
            let sessionID = measurementSession
            let sampleDate = old.content.state.sampleDate
            enqueue {
                await old.end(nil, dismissalPolicy: .immediate)
                notify?(.ended, publication, sessionID, sampleDate)
            }
        }
    }

    func publish(coolant: Reading, source: DataSource, level: ThermalLevel, badge: CoolantBadge?) {
        guard coolant.isFresh(at: Date()) else {
            markActivityStale()
            return
        }
        linkIsInterrupted = false
        lastLevel = level
        let air = outside?.current(at: .now)
        let changed = lastPublishedLevel != level || lastPublishedSource != source || self.badge != badge
            || air?.source != lastOutside?.source || air?.city != lastOutside?.city
            || air?.checkedECU != lastOutside?.checkedECU
        lastOutside = air
        self.badge = badge
        buffer.recordTemperature(coolant, level: level)
        lastPublishedLevel = level
        lastPublishedSource = source
        if let expires = activity?.content.staleDate, expires.timeIntervalSinceNow <= 5 {
            publishActivityIfDue(force: true)
        }

        if changed || (lastWidgetAttempt.map { coolant.timestamp.timeIntervalSince($0) >= 30 } ?? true) {
            lastWidgetAttempt = coolant.timestamp
            let snapshot = WidgetSnapshot(source: source, temperature: Int(coolant.value),
                                          sampleDate: coolant.timestamp, level: level, badge: badge, outside: air)
            if WidgetSnapshotStore.write(snapshot),
               changed || (lastWidgetReload.map { coolant.timestamp.timeIntervalSince($0) >= 60 } ?? true) {
                lastWidgetReload = coolant.timestamp
                WidgetCenter.shared.reloadTimelines(ofKind: "CoolantSnapshot")
            }
        }

    }

    func publishActivityIfDue(force: Bool = false) {
        guard hasActiveHandle, pendingUpdateID == nil,
              force || clock.shouldPublish(at: DriveClock.now, level: lastLevel) else { return }
        let session = generation
        let id = UUID()
        pendingUpdateID = id
        enqueue { [weak self] in
            guard let self, self.pendingUpdateID == id, self.generation == session else { return }
            self.pendingUpdateID = nil
            guard let activity = self.activity, self.hasActiveHandle else { return }
            // Read the latest state at submission time, even if an earlier update was slow.
            let publication = self.publications.next
            let update = self.content(at: .now, publication: publication)
            self.publications.commit(publication)
            self.clock.published(at: DriveClock.now, level: self.lastLevel)
            let notify = self.onEvent
            let sessionID = self.measurementSession
            notify?(.submitting, publication, sessionID, update.state.sampleDate)
            await activity.update(update)
            notify?(.updateReturned, publication, sessionID, update.state.sampleDate)
        }
    }

    func markActivityStale() {
        guard !linkIsInterrupted else {
            publishActivityIfDue(force: showsDiagnostics)
            return
        }
        linkIsInterrupted = true
        buffer.interrupt()
        clock.resetSpacing()
        clearWidget()
        cancelDeferredStart()
        if hasActiveHandle { onEvent?(.stale, publications.current, measurementSession, activity?.content.state.sampleDate) }
        publishActivityIfDue(force: true)
    }

    func markTemperatureUnavailable() {
        buffer.invalidateTemperature()
        if lastPublishedLevel != nil { clearWidget() }
        cancelDeferredStart()
        publishActivityIfDue(force: true)
    }

    func resetMeasurements() {
        buffer = CarPlayActivityBuffer()
        linkIsInterrupted = true
        lastLevel = .normal
        clock.resetSpacing()
    }

    private func request(source: DataSource, coolant: Reading, level: ThermalLevel, badge: CoolantBadge?) throws {
        linkIsInterrupted = false
        lastLevel = level
        self.badge = badge
        buffer.recordTemperature(coolant, level: level)
        let publication = publications.next
        let initial = content(at: .now, publication: publication)
        let handle = try Activity.request(attributes: CarGaugeAttributes(source: source), content: initial, pushType: nil)
        activity = handle
        publications.commit(publication)
        clock.published(at: DriveClock.now, level: level)
        onEvent?(.started, publication, measurementSession, initial.state.sampleDate)
        observe(handle)
    }

    private func observe(_ handle: Activity<CarGaugeAttributes>) {
        stateObserver?.cancel()
        stateObserver = Task { @MainActor [weak self] in
            for await state in handle.activityStateUpdates {
                guard let self, self.activity?.id == handle.id else { return }
                if state == .stale { self.onEvent?(.systemStale, self.publications.current, self.measurementSession, handle.content.state.sampleDate) }
                if state == .dismissed || state == .ended {
                    self.activity = nil
                    self.onEvent?(state == .dismissed ? .dismissed : .observedEnd,
                                  self.publications.current, self.measurementSession, handle.content.state.sampleDate)
                    return
                }
            }
        }
    }

    func clearWidget() {
        lastWidgetAttempt = nil
        lastWidgetReload = nil
        lastPublishedLevel = nil
        lastPublishedSource = nil
        if WidgetSnapshotStore.clear() { WidgetCenter.shared.reloadTimelines(ofKind: "CoolantSnapshot") }
    }

    static func isRetryableStartError(_ error: any Error) -> Bool {
        guard let error = error as? PresentationError else { return false }
        return error != .activitiesDisabled
    }

    private func cancelDeferredStart() {
        let completion = deferredStartCompletion
        deferredStartCompletion = nil
        startGate.release()
        completion?(PresentationError.interrupted)
    }

    private func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = lifecycle
        let id = UUID()
        lifecycleID = id
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await operation()
            if self?.lifecycleID == id {
                self?.lifecycle = nil
                self?.lifecycleID = nil
            }
        }
        lifecycle = task
    }

    private func content(at now: Date, publication: UInt64) -> ActivityContent<CarGaugeAttributes.ContentState> {
        let diagnostics = showsDiagnostics
            ? CarPlayActivityDiagnostics(publication: publication, ble: bleStatus, obd: obdStatus)
            : nil
        let state = buffer.state(at: now, diagnostics: diagnostics, temperatureOnly: true, badge: badge, outside: outside?.current(at: now))
        let staleDate = state.coolant == nil ? now : state.coolantExpiresAt
        return ActivityContent(state: state, staleDate: staleDate, relevanceScore: 0)
    }

    private enum PresentationError: LocalizedError {
        case activitiesDisabled, noFreshData, needsForeground, interrupted
        var errorDescription: String? {
            switch self {
            case .activitiesDisabled: "Разрешите Live Activities для CarGauge в настройках iPhone."
            case .noFreshData: "Дождитесь свежего показания температуры."
            case .needsForeground: "Откройте CarGauge, чтобы запустить Live Activity."
            case .interrupted: "Запуск Live Activity прерван. Дождитесь свежего замера."
            }
        }
    }
}
