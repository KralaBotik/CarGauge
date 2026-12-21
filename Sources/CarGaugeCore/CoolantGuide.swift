/// Owner's display preference. Never used to classify a drive, enable a
/// diagnostic rule, change alert hysteresis, or infer the start of a trip.
public struct CoolantGuide: Hashable, Codable, Sendable {
    public static let defaultGoal = 40
    public let goal: Int
    public let operating: Int

    public init(goal: Int = Self.defaultGoal, thresholds: ThermalThresholds = .standard) {
        operating = thresholds.operating
        self.goal = min(operating, max(0, goal))
    }

    public enum Stage: Sendable { case warming, reached, operating, warning, critical }

    /// The caller must enforce the freshness policy of its surface first.
    public func stage(for temperature: Int?, alert: ThermalLevel) -> Stage? {
        guard let temperature else { return nil }
        switch alert {
        case .critical: return .critical
        case .warning: return .warning
        case .normal:
            if temperature >= operating { return .operating }
            return temperature >= goal ? .reached : .warming
        }
    }
}
