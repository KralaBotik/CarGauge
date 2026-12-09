import Foundation

/// A one-shot experiment can restore its pending request across launches.
/// Consuming it before talking to the ECU prevents looping on a parked adapter.
public enum AutonomousStartProbePolicy {
    public static let observationLimit: TimeInterval = 12
    public static let initialConnectDelay: TimeInterval = 30

    public enum EngineObservation: Equatable, Sendable {
        case running, stopped, insufficient
    }

    public static func matches(armed: UUID?, verified: UUID?, observed: UUID) -> Bool {
        armed == observed && verified == observed
    }

    public static func classify(coolant: Reading, rpm: Reading?, at now: Date) -> EngineObservation {
        guard coolant.value.isFinite, (-40...215).contains(coolant.value), coolant.timestamp <= now, coolant.isFresh(at: now),
              let rpm, rpm.timestamp <= now, rpm.isFresh(at: now), rpm.value.isFinite, rpm.value >= 0 else { return .insufficient }
        return rpm.value == 0 ? .stopped : .running
    }
}


public struct AutonomousStartTicket: Codable, Equatable, Sendable {
    public let adapter: UUID
    public let session: UUID
    public private(set) var isConsumed = false

    public init(adapter: UUID, session: UUID = UUID()) {
        self.adapter = adapter
        self.session = session
    }

    /// The persisted consumed state permits cleanup after a crash only.
    public func consuming(for observed: UUID) -> Self? {
        guard observed == adapter, !isConsumed else { return nil }
        var result = self
        result.isConsumed = true
        return result
    }
}
