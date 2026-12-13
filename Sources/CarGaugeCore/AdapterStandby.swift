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
        lostWhileRunning = time - lastRunning < 15
        sawRunning = false
    }

    public func expired(at now: Double) -> Bool { now - lastRunning >= 60 }

}
