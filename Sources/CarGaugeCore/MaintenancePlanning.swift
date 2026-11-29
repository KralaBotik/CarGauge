import Foundation

public struct MaintenanceCounters: Sendable {
    public var odometerKm: Double?
    public var engineHours: Double?
    public var odometerCertainty: MaintenanceCertainty
    public var engineHoursCertainty: MaintenanceCertainty
    public var estimatedOdometerKm: Double?
    public var observedEngineHours: Double?
    public var odometerDate: Date?

    public init(odometerKm: Double? = nil, engineHours: Double? = nil,
                odometerCertainty: MaintenanceCertainty = .exact, engineHoursCertainty: MaintenanceCertainty = .exact,
                estimatedOdometerKm: Double? = nil, observedEngineHours: Double? = nil, odometerDate: Date? = nil) {
        self.odometerKm = odometerKm
        self.engineHours = engineHours
        self.odometerCertainty = odometerKm == nil ? .unknown : odometerCertainty
        self.engineHoursCertainty = engineHours == nil ? .unknown : engineHoursCertainty
        self.estimatedOdometerKm = estimatedOdometerKm
        self.observedEngineHours = observedEngineHours
        self.odometerDate = odometerDate
    }

    /// Prompt for a current reading after a month without a manual confirmation.
    /// This is a data freshness rule and does not predict actual distance.
    public func odometerNeedsReview(at now: Date) -> Bool {
        odometerDate.map { now < $0 || now.timeIntervalSince($0) > 30 * 86_400 } ?? false
    }
}

extension MaintenanceLedger {
    /// The reported odometer remains the owner's value. The separate estimate
    /// accumulates only observed distance since its timestamp.
    public func odometerCounters(observed: MaintenanceUsage = .init()) -> MaintenanceCounters {
        let latest = latestOdometer
        let odometer = latest?.odometer.value
        let estimate = odometer.flatMap { baseline in
            observed.distanceKm.flatMap { distance in
                distance.isFinite && distance > 0 && (baseline + distance).isFinite ? baseline + distance : nil
            }
        }
        return MaintenanceCounters(odometerKm: odometer, engineHours: latest?.engineHours.value,
                                   odometerCertainty: latest?.odometer.certainty ?? .unknown,
                                   engineHoursCertainty: latest?.engineHours.certainty ?? .unknown,
                                   estimatedOdometerKm: estimate,
                                   observedEngineHours: observed.engineHours.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil },
                                   odometerDate: latest?.date)
    }
}

public enum MaintenanceDueState: String, Codable, Sendable, CaseIterable, Identifiable {
    case unknownHistory, notNeeded, soon, due, overdue, requiresInspection, replacementRecommended, verifyOdometer
    public var id: Self { self }
    public var title: String {
        switch self {
        case .unknownHistory: "История или интервал неизвестны"
        case .notNeeded: "Срок пока не наступил"
        case .soon: "Скоро потребуется"
        case .due: "Срок наступил"
        case .overdue: "Просрочено"
        case .requiresInspection: "Требуется осмотр"
        case .verifyOdometer: "Сверьте пробег по одометру"
        case .replacementRecommended: "Осмотром рекомендована замена"
        }
    }

    public var rank: Int {
        switch self {
        case .replacementRecommended: 6
        case .overdue: 5
        case .due: 4
        case .requiresInspection, .verifyOdometer: 3
        case .soon: 2
        case .unknownHistory: 1
        case .notNeeded: 0
        }
    }

    public var canRemind: Bool { rank >= 2 }
}

public struct MaintenanceDue: Identifiable, Sendable {
    public var id: String {
        if let rule { return rule.id.uuidString + (position.map { "-" + $0.rawValue } ?? "") }
        return component.id + (recordID == nil ? "-catalog" : "-inspection-" + (position?.rawValue ?? "unspecified"))
    }
    public var title: String { position.map { component.title + " · " + $0.title } ?? component.title }
    public let component: MaintenanceComponent
    public let state: MaintenanceDueState
    public let dueDate: Date?
    public let dueKm: Double?
    public let dueHours: Double?
    public let approximate: Bool
    public let rule: MaintenanceRule?
    public let recordID: UUID?
    public var position: MaintenancePosition? = nil
    public var exactCalendarDate = false
}

public enum MaintenanceDueEvaluator {
    public static func statuses(ledger: MaintenanceLedger, current: MaintenanceCounters, now: Date = .now,
                                calendar: Calendar = .current) -> [MaintenanceDue] {
        var result: [MaintenanceDue] = []
        let rules = ledger.rules.filter { $0.regime == nil || $0.regime == ledger.settings.regime }
        for component in ledger.components {
            let rulesForComponent = rules.filter { $0.componentID == component.id }
            let tracked = ledger.records.filter { record in
                (record.date.value.map { $0 <= now } ?? true) && record.work.contains { $0.componentID == component.id }
            }
            for rule in rulesForComponent {
                let positions: [MaintenancePosition?] = component.positionedParts.isEmpty
                    ? [nil] : component.positionedParts.map(Optional.some)
                let perPosition = positions.map { position in
                    let anchor = latest(tracked.filter { record in
                        record.work.contains { work in
                            guard work.componentID == component.id, work.operation == rule.operation else { return false }
                            if let position { return covers(work.servicePosition, position: position) }
                            return work.servicePosition == .all || work.servicePosition == .unspecified
                        }
                    })
                    return schedule(rule: rule, component: component, anchor: anchor, current: current,
                                    settings: ledger.settings, now: now, calendar: calendar, position: position)
                }
                if let first = perPosition.first, perPosition.count > 1,
                   perPosition.allSatisfy({ $0.recordID == first.recordID }) {
                    // The same work covered every side. One row and reminder suffice.
                    var whole = first
                    whole.position = nil
                    result.append(whole)
                } else {
                    result += perPosition
                }
            }
            let findings = observedConditions(component: component, records: tracked, settings: ledger.settings,
                                              now: now, calendar: calendar)
            result += findings
            if findings.isEmpty && rulesForComponent.isEmpty {
                result.append(.init(component: component, state: .unknownHistory, dueDate: nil, dueKm: nil,
                                    dueHours: nil, approximate: false, rule: nil, recordID: nil))
            }
        }
        return result.sorted {
            $0.state.rank == $1.state.rank ? $0.component.title < $1.component.title : $0.state.rank > $1.state.rank
        }
    }

    private static func latest(_ records: [MaintenanceRecord]) -> MaintenanceRecord? {
        let exact = records.filter { $0.date.certainty == .exact && $0.date.value != nil }
        let candidates = exact.isEmpty ? records : exact
        if candidates.count == 1 { return candidates.first }
        guard let date = candidates.compactMap(\.date.value).max() else { return nil }
        let latest = candidates.filter { $0.date.value == date }
        // Insertion order does not resolve two records at the same work date.
        return latest.count == 1 ? latest.first : nil
    }

    private static func schedule(rule: MaintenanceRule, component: MaintenanceComponent, anchor: MaintenanceRecord?,
                                 current: MaintenanceCounters, settings: MaintenanceSettings, now: Date,
                                 calendar: Calendar, position: MaintenancePosition?) -> MaintenanceDue {
        let start = calendar.startOfDay(for: now)
        let dueDate = rule.months.flatMap { months in
            anchor?.date.value.flatMap { calendar.date(byAdding: .month, value: months, to: calendar.startOfDay(for: $0)) }
        }
        let dueKm = rule.distanceKm.flatMap { distance in anchor?.odometer.value.map { $0 + distance } }
        let dueHours = rule.engineHours.flatMap { hours in anchor?.engineHours.value.map { $0 + hours } }
        let calendarStatus = dueDate.map {
            let remaining = calendar.dateComponents([.day], from: start, to: $0).day
            return severity(remaining.map(Double.init), lead: Double(settings.leadDays), exact: anchor?.date.certainty == .exact)
        }
        let mileageStatus: MaintenanceDueState? = dueKm.map { limit in
            let remainder = current.odometerKm.flatMap { value in
                value >= (anchor?.odometer.value ?? .infinity) ? limit - value : nil
            }
            if let remainder, remainder > 0, let estimate = current.estimatedOdometerKm, estimate >= limit {
                return .verifyOdometer
            }
            if let remainder, remainder > 0, current.odometerNeedsReview(at: now) {
                return .verifyOdometer
            }
            return severity(remainder, lead: settings.leadKm,
                            exact: current.odometerCertainty == .exact && anchor?.odometer.certainty == .exact)
        }
        let hoursStatus = dueHours.map { limit in
            severity(current.engineHours.flatMap { value in value >= (anchor?.engineHours.value ?? .infinity) ? limit - value : nil },
                     lead: settings.leadHours, exact: current.engineHoursCertainty == .exact && anchor?.engineHours.certainty == .exact)
        }
        let axes = [(rule.months != nil, calendarStatus), (rule.distanceKm != nil, mileageStatus),
                    (rule.engineHours != nil, hoursStatus)].filter { $0.0 }.map { $0.1 ?? .unknownHistory }
        let state = axes.max { $0.rank < $1.rank } ?? .unknownHistory
        let approximate = (dueDate != nil && anchor?.date.certainty == .approximate)
            || (dueKm != nil && (anchor?.odometer.certainty == .approximate || current.odometerCertainty == .approximate))
            || (dueHours != nil && (anchor?.engineHours.certainty == .approximate || current.engineHoursCertainty == .approximate))
        return .init(component: component, state: state, dueDate: dueDate, dueKm: dueKm, dueHours: dueHours,
                     approximate: approximate, rule: rule, recordID: anchor?.id, position: position,
                     exactCalendarDate: dueDate != nil && anchor?.date.certainty == .exact)
    }

    private static func severity(_ remainder: Double?, lead: Double, exact: Bool) -> MaintenanceDueState {
        guard exact, let remainder, remainder.isFinite else { return .unknownHistory }
        if remainder < 0 { return .overdue }
        if remainder == 0 { return .due }
        if remainder <= lead { return .soon }
        return .notNeeded
    }

    private static func observedConditions(component: MaintenanceComponent, records: [MaintenanceRecord],
                                           settings: MaintenanceSettings, now: Date, calendar: Calendar) -> [MaintenanceDue] {
        let works = records.flatMap { record in
            record.work.enumerated().filter { $0.element.componentID == component.id }.map { (record, $0.offset, $0.element) }
        }
        var pending: [MaintenancePosition: MaintenanceDue] = [:]
        for (record, index, work) in works {
            guard let inspection = work.inspection,
                  inspection.finding == .replacement || inspection.finding == .recheck || inspection.nextCheck != nil
            else { continue }
            let physical = component.positionedParts.filter { covers(inspection.position, position: $0) }
            let targets = physical.isEmpty ? [inspection.position] : physical
            for position in targets {
                let resolved = works.contains { later, laterIndex, change in
                    let scope = change.operation == .replacement
                        ? change.servicePosition : change.inspection?.position ?? .unspecified
                    guard covers(scope, position: position),
                          change.operation == .replacement || (change.operation == .inspection && change.inspection?.finding == .satisfactory)
                    else { return false }
                    if later.id == record.id {
                        return later.date.certainty == .exact && later.date.value != nil
                            && laterIndex > index && change.operation == .replacement
                    }
                    guard later.date.certainty == .exact, let date = later.date.value,
                          record.date.certainty == .exact, let reference = record.date.value else { return false }
                    return date > reference
                }
                guard !resolved else { continue }
                let state: MaintenanceDueState
                if inspection.finding == .replacement {
                    state = .replacementRecommended
                } else if let date = inspection.nextCheck {
                    let remaining = calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                                            to: calendar.startOfDay(for: date)).day ?? 0
                    state = remaining <= 0 ? .requiresInspection : (remaining <= settings.leadDays ? .soon : .notNeeded)
                } else {
                    state = .requiresInspection
                }
                if let previous = pending[position] {
                    if previous.state.rank > state.rank { continue }
                    if previous.state == state, let date = previous.dueDate,
                       inspection.nextCheck.map({ date <= $0 }) ?? true { continue }
                }
                pending[position] = .init(component: component, state: state, dueDate: inspection.nextCheck,
                    dueKm: nil, dueHours: nil, approximate: record.date.certainty != .exact, rule: nil,
                    recordID: record.id, position: position, exactCalendarDate: inspection.nextCheck != nil)
            }
        }
        return MaintenancePosition.allCases.compactMap { pending[$0] }
    }

    private static func covers(_ scope: MaintenancePosition, position: MaintenancePosition) -> Bool {
        if scope == .all || scope == position { return true }
        if scope == .front { return position == .frontLeft || position == .frontRight }
        if scope == .rear { return position == .rearLeft || position == .rearRight }
        return false
    }
}
