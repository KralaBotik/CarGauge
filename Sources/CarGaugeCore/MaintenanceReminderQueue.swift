import Foundation

public struct MaintenanceReminderSlot: Sendable {
    public let reminderID: String
    public let maintenanceID: String
    public let date: Date

    public init(reminderID: String, maintenanceID: String, date: Date) {
        self.reminderID = reminderID
        self.maintenanceID = maintenanceID
        self.date = date
    }
}

public struct MaintenanceReminderQueue: Sendable {
    public let scheduled: [MaintenanceReminderSlot]
    public let deferred: [MaintenanceReminderSlot]

    /// Allocate one nearest reminder per item before keeping additional
    /// reminders for that item. The remaining dates are visible as a backlog.
    public init(_ items: [MaintenanceReminderSlot], limit: Int = 24) {
        let ordered = items.sorted {
            $0.date == $1.date ? $0.reminderID < $1.reminderID : $0.date < $1.date
        }
        var seenItems: Set<String> = []
        var seenReminders: Set<String> = []
        var first: [MaintenanceReminderSlot] = []
        var repeats: [MaintenanceReminderSlot] = []
        for item in ordered where seenReminders.insert(item.reminderID).inserted {
            if seenItems.insert(item.maintenanceID).inserted { first.append(item) }
            else { repeats.append(item) }
        }
        let capacity = max(0, limit)
        let ranked = first + repeats
        scheduled = Array(ranked.prefix(capacity))
        deferred = Array(ranked.dropFirst(capacity))
    }
}
