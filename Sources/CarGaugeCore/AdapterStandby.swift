import Foundation

/// Persistent permission and attempt budget for a single verified adapter.
/// A connection is not a trip. A successful engine observation is the only
/// automatic event that buys another parked check.
public struct AdapterStandby: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        case waiting, checking, driving, held, paused
    }

    public static let sleepAllowance: TimeInterval = 35 * 60
    public static let lostLinkDelay: TimeInterval = 15
    public let adapter: UUID
    public private(set) var phase: Phase = .waiting
    public private(set) var notBefore: Date?
    public private(set) var hasSpare = true
    public private(set) var recoveringDrive = false

    // Absent in build 21. Keep the budget even after one positive response:
    // a flapping link must not earn a new sequence on every reconnect.
    public struct Recovery: Codable, Equatable, Sendable {
        public static let lifetime: TimeInterval = 120
        fileprivate static let delays: [TimeInterval] = [AdapterStandby.lostLinkDelay, 20, 40]
        public let started: Date
        public fileprivate(set) var attempt: Int
        public fileprivate(set) var quickStep: Int?

        public func remaining(at now: Date) -> TimeInterval {
            let elapsed = now.timeIntervalSince(started)
            guard elapsed >= 0 else { return 0 }
            return max(0, Self.lifetime - elapsed)
        }
    }
    public private(set) var recovery: Recovery?

    /// Move the short background retries onto CoreBluetooth before iOS can
    /// suspend the app. These replace (not supplement) the 2/8 second sleeps.
    public mutating func beginBackgroundRecovery(at now: Date) -> Bool {
        guard phase == .driving, recovery == nil, hasSpare else { return false }
        phase = .waiting
        recoveringDrive = true
        departureRetries = nil
        recovery = Recovery(started: now, attempt: 0, quickStep: 1)
        notBefore = now + 2
        return true
    }

    /// A distinct system signal permits bounded retries before engine evidence.
    /// No new budget on process restart, duplicate intent or scene change.
    public private(set) var departureRetries: Int?
    public mutating func retryDeparture(at now: Date, pendingFailed: Bool = false) -> Bool {
        let delays: [TimeInterval] = [1, 3, 8, 20]
        guard phase == .waiting || phase == .checking, recovery == nil,
              let lastTripSignal, let count = departureRetries, delays.indices.contains(count),
              now >= lastTripSignal, now.timeIntervalSince(lastTripSignal) + delays[count] < 60,
              pendingFailed || delay(at: now) == 0 else { return false }
        phase = .waiting
        departureRetries = count + 1
        notBefore = now + delays[count]
        return true
    }

    /// Request a successor only after a concrete failure. Re-entry, scene
    /// changes and a pending connect are not failures and spend no attempts.
    public mutating func retryDrive(at now: Date, pendingFailed: Bool = false) -> Bool {
        guard var budget = recovery, hasSpare,
              (recoveringDrive && (phase == .waiting || phase == .checking)) || phase == .driving,
              pendingFailed || delay(at: now) == 0, Recovery.delays.indices.contains(budget.attempt) else { return false }
        let delay: TimeInterval
        if budget.quickStep == 1 {
            delay = 8
            budget.quickStep = 2
        } else {
            delay = Recovery.delays[budget.attempt]
            budget.attempt += 1
            budget.quickStep = nil
        }
        guard budget.remaining(at: now) > delay else { return false }
        recovery = budget
        phase = .waiting
        recoveringDrive = true
        notBefore = now.addingTimeInterval(delay)
        return true
    }

    public mutating func stableDriveObserved() {
        guard phase == .driving else { return }
        recovery = nil
    }

    // Optional for upgrade from build 19. Debounce only attempts to wake
    // a parked adapter. Joining a running session never spends its budget.
    public private(set) var lastTripSignal: Date?

    public enum TripAction: Equatable, Sendable {
        case ignore, duplicate, join, awaitAdapter, expedite, replaceStalled
    }

    /// The caller is a system-invoked automation, not a radio callback or
    /// proof of CarPlay, engine state, user identity or vehicle identity.
    public mutating func tripSignal(verified: UUID?, running: Bool, at now: Date, silence: TimeInterval = 0) -> TripAction {
        guard adapter == verified, phase != .paused else { return .ignore }
        if running {
            guard phase == .checking || phase == .driving else { return .ignore }
            // A suspended task can still look "running" hours later. Only
            // an external event may retire it beyond both watchdog windows.
            if silence < 90 {
                // didConnect can precede the intent. Join the same transport,
                // but allow this departure to recover a failed initial handshake.
                if phase == .checking, recovery == nil,
                   lastTripSignal.map({ now.timeIntervalSince($0) >= 180 }) ?? true {
                    lastTripSignal = now
                    departureRetries = 0
                }
                return .join
            }
        } else if phase != .waiting && phase != .held { return .ignore }
        if let lastTripSignal, (0..<180).contains(now.timeIntervalSince(lastTripSignal)) {
            return .duplicate
        }
        lastTripSignal = now
        let early = delay(at: now) > 0
        if phase == .held || running || recovery?.remaining(at: now) == 0 {
            // Permit this explicit check, never a new chain of parked retries.
            recoveringDrive = false
            recovery = nil
            hasSpare = false
        }
        departureRetries = recovery == nil ? 0 : nil
        phase = .waiting
        notBefore = nil
        if running { return .replaceStalled }
        return early ? .expedite : .awaitAdapter
    }

    public init(adapter: UUID) { self.adapter = adapter }

    public mutating func manualStop() {
        departureRetries = nil
        recovery = nil
        phase = .paused
        notBefore = nil
        recoveringDrive = false
    }

    public mutating func manualStart() {
        departureRetries = nil
        recovery = nil
        phase = .checking
        notBefore = nil
        recoveringDrive = false
        hasSpare = true
    }

    public mutating func restore(at now: Date) {
        switch phase {
        case .driving:
            recoveringDrive = true
            phase = .waiting
            notBefore = nil
        case .checking:
            // A crash during initialization must not create a wake loop.
            release(at: now, linkLost: false)
        default: break
        }
    }

    public func delay(at now: Date) -> TimeInterval {
        min(max(0, notBefore?.timeIntervalSince(now) ?? 0), Self.sleepAllowance)
    }

    public mutating func takeConnection(_ id: UUID, verified: UUID?, at now: Date) -> Bool {
        guard phase == .waiting, delay(at: now) == 0,
              AutonomousStartProbePolicy.matches(armed: adapter, verified: verified, observed: id) else { return false }
        // A system connect can remain pending overnight. Never treat a
        // new departure as the tail of yesterday's session.
        if let recovery, recovery.remaining(at: now) == 0 {
            self.recovery = nil
            recoveringDrive = false
            hasSpare = false
        }
        notBefore = nil
        phase = .checking
        return true
    }

    public mutating func engineObserved() {
        guard phase == .checking else { return }
        phase = .driving
        departureRetries = nil
        recoveringDrive = false
        hasSpare = true
    }

    public mutating func hold() {
        departureRetries = nil
        guard phase != .paused else { return }
        recovery = nil
        phase = .held
        recoveringDrive = false
        notBefore = nil
    }

    public mutating func release(at now: Date, linkLost: Bool) {
        departureRetries = nil
        guard phase != .paused, phase != .held else { return }
        guard hasSpare else { hold(); return }
        recoveringDrive = linkLost && phase == .driving && recovery == nil
        recovery = recoveringDrive ? Recovery(started: now, attempt: 1) : nil
        // Only explicit transient failures may advance the same recovery.
        // A stop or exhausted budget leaves one post-sleep check.
        hasSpare = recoveringDrive
        phase = .waiting
        notBefore = now.addingTimeInterval(recoveringDrive ? Self.lostLinkDelay : Self.sleepAllowance)
    }
}

/// Only distinct, uninterrupted, confirmed engine observations on the same
/// connection count. Client uses a monotonic clock, never elapsed wall time.
public struct RecoveryStability: Sendable {
    private var first: Double?
    private var last: Double?
    private var count = 0

    public init() {}

    public mutating func observe(_ observation: AutonomousStartProbePolicy.EngineObservation,
                                at time: Double) -> Bool {
        guard observation == .running, time.isFinite else {
            self = Self()
            return false
        }
        if let last {
            guard time > last else { return false }
            if time - last > 8 { self = Self() }
        }
        if first == nil { first = time }
        last = time
        count += 1
        return count >= 10 && time - (first ?? time) >= 30
    }
}

/// Zero is evidence for EngineIdleMonitor. Missing RPM is only a reason
/// to stop consuming power, never proof that the engine is off.
public struct EngineEvidenceWindow: Sendable {
    private static let evidenceLifetime: Double = 60
    private var lastRunning: Double
    private var sawRunning = false
    public private(set) var lostWhileRunning = false
    public private(set) var lastWasZero = false
    public init(start: Double) { lastRunning = start }

    public mutating func observe(_ observation: AutonomousStartProbePolicy.EngineObservation, now: Double) {
        switch observation {
        case .running:
            lastRunning = now
            sawRunning = true
            lastWasZero = false
            lostWhileRunning = false
        case .stopped:
            sawRunning = false
            lastWasZero = true
            lostWhileRunning = false
        case .insufficient: break
        }
    }

    public mutating func disconnected(at time: Double) {
        guard sawRunning else { return }
        // The delegate may run late after suspension. The 15-second
        // reconnect delay isn't an expiry time for engine evidence.
        lostWhileRunning = time >= lastRunning && !expired(at: time)
        sawRunning = false
    }

    public func expired(at now: Double) -> Bool { now - lastRunning >= Self.evidenceLifetime }

    /// Remaining evidence for entry into bounded recovery. Never refresh
    /// the budget on a timeout or infer that the motor is still running.
    public func recoveryRemaining(at now: Double) -> TimeInterval {
        guard lostWhileRunning, now >= lastRunning else { return 0 }
        return max(0, Self.evidenceLifetime - (now - lastRunning))
    }

}
