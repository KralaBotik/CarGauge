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
            if silence < 90 { return .join }
        } else if phase != .waiting && phase != .held { return .ignore }
        if let lastTripSignal, (0..<180).contains(now.timeIntervalSince(lastTripSignal)) {
            return .duplicate
        }
        lastTripSignal = now
        let early = delay(at: now) > 0
        if phase == .held || running {
            // Permit this explicit check, never a new chain of parked retries.
            recoveringDrive = false
            hasSpare = false
        }
        phase = .waiting
        notBefore = nil
        if running { return .replaceStalled }
        return early ? .expedite : .awaitAdapter
    }

    public init(adapter: UUID) { self.adapter = adapter }

    public mutating func manualStop() {
        phase = .paused
        notBefore = nil
        recoveringDrive = false
    }

    public mutating func manualStart() {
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
        notBefore = nil
        phase = .checking
        return true
    }

    public mutating func engineObserved() {
        guard phase == .checking else { return }
        phase = .driving
        recoveringDrive = false
        hasSpare = true
    }

    public mutating func hold() {
        guard phase != .paused else { return }
        phase = .held
        recoveringDrive = false
        notBefore = nil
    }

    public mutating func release(at now: Date, linkLost: Bool) {
        guard phase != .paused, phase != .held else { return }
        guard hasSpare else { hold(); return }
        recoveringDrive = linkLost && phase == .driving
        // One short recovery may still find an already stopped car.
        // Leave the final post-sleep check intact in that case.
        hasSpare = recoveringDrive
        phase = .waiting
        notBefore = now.addingTimeInterval(recoveringDrive ? Self.lostLinkDelay : Self.sleepAllowance)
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

    /// Remaining grace for a *single* pending connection. Never refresh
    /// the budget on a timeout or infer that the motor is still running.
    public func recoveryRemaining(at now: Double) -> TimeInterval {
        guard lostWhileRunning, now >= lastRunning else { return 0 }
        return max(0, Self.evidenceLifetime - (now - lastRunning))
    }

}
