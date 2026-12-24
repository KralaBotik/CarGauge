import Foundation

/// A turn starts with 0105 and 010C. Only use the remaining time on the
/// serialized ELM connection, taking account of an already ageing RPM sample.
public struct DrivePollBudget: Sendable {
    private var primary = 0.30
    private var secondary = 0.18
    var secondaryPrediction: Double { secondary }
    private var diagnostic = 0.20
    private var pendingTurns = 0
    private var support = 0.20
    public init() {}

    public func period(background: Bool) -> Double {
        min(3.5, max(background ? 2 : 1, primary + secondary * 3 + 0.08))
    }

    /// Called after coolant, before RPM + voltage. Waiting a whole extra turn
    /// on a slow adapter can exceed the five-second display lifetime even
    /// with a nominal 2.5-second cadence. Account for both remaining replies.
    public func needsVoltage(at time: Double, lastResponse: Double?) -> Bool {
        guard let lastResponse else { return true }
        let age = time - lastResponse
        return age >= 2.5 || age + period(background: true) + 2 * secondary + 0.20 >= 5
    }

    public func extrasDeadline(nextCoolantAt: Double, rpm: DriveReading?) -> Double {
        guard let rpm, rpm.signal == .rpm, rpm.quality == .received else { return nextCoolantAt }
        return min(nextCoolantAt, rpm.monotonic + DriveSignal.rpm.pollDeadline - 0.10)
    }

    public var diagnosticReserve: Double { diagnostic + 0.04 }

    /// Keep a pending diagnostic step from being crowded out by three
    /// secondary PIDs on every turn. Only make room when a reply could fit.
    public mutating func secondaryDeadline(at time: Double, until deadline: Double,
                                           diagnosticPending: Bool) -> Double {
        guard diagnosticPending else {
            pendingTurns = 0
            return deadline
        }
        pendingTurns = min(6, pendingTurns + 1)
        guard pendingTurns == 6, deadline - time >= diagnosticReserve else { return deadline }
        pendingTurns = 0
        return deadline - diagnosticReserve
    }

    public func canProbe(at time: Double, until deadline: Double) -> Bool { deadline - time >= support }
    public func canDiagnose(at time: Double, until deadline: Double) -> Bool { deadline - time >= diagnostic }

    public mutating func observePrimary(_ elapsed: Double) {
        primary = Self.updated(primary, elapsed, maximum: 3)
    }

    public mutating func observeSecondary(_ elapsed: Double) {
        secondary = Self.updated(secondary, elapsed)
    }

    public mutating func observeSupport(_ elapsed: Double) {
        support = Self.updated(support, elapsed)
        observeSecondary(elapsed)
    }

    public mutating func observeDiagnostic(_ elapsed: Double) {
        // The dashboard may check for due work without sending a command.
        guard elapsed >= 0.005 else { return }
        diagnostic = Self.updated(diagnostic, elapsed)
        pendingTurns = 0
    }

    private static func updated(_ prior: Double, _ observed: Double, maximum: Double = 2) -> Double {
        guard observed > 0, observed.isFinite else { return prior }
        return 0.7 * prior + 0.3 * max(0.08, min(observed, maximum))
    }
}

/// A single consumer writes observations and lifecycle boundaries in order.
/// Reserve a slot for a gap *after* accepted frames, even if the writer stalls.
/// Do not bridge discarded frames when storage becomes available again.
public struct DriveHistoryQueue: Sendable {
    public enum Write: Sendable {
        case frame(UUID, TripFrame, ThermalLevel?)
        case boundary(UUID, String, Bool)
        case diagnostic(UUID, DiagnosticReport)
    }

    private var pending: [Write] = []
    private let capacity = 32
    public init() {}

    /// Returns false for a dropped observation. Boundaries for a single owner
    /// coalesce only when no frames intervene. A final stop supersedes a gap.
    public mutating func append(_ item: Write) -> Bool {
        guard pending.count >= capacity else {
            pending.append(item)
            return true
        }
        let owner: UUID
        let reason: String
        let resume: Bool
        let accepted: Bool
        switch item {
        case .frame(let id, _, _):
            (owner, reason, resume, accepted) = (id, "storage_interrupted", true, false)
        case .diagnostic:
            return false
        case .boundary(let id, let cause, let mayResume):
            (owner, reason, resume, accepted) = (id, cause, mayResume, true)
        }
        if case .boundary(let previous, let prior, let mayResume) = pending.last, previous == owner {
            let cause = prior == "storage_interrupted" ? prior : reason
            pending[pending.count - 1] = .boundary(owner, cause, mayResume && resume)
            return accepted
        }
        guard pending.count == capacity else { return false }
        pending.append(.boundary(owner, reason, resume))
        return accepted
    }

    public mutating func pop() -> Write? {
        pending.isEmpty ? nil : pending.removeFirst()
    }
}
