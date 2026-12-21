import ActivityKit
import CarGaugeCore
import Foundation

struct CarGaugeAttributes: ActivityAttributes {
    typealias ContentState = CarPlayActivityState

    let source: DataSource
}

struct WidgetSnapshot: Codable {
    let source: DataSource
    let temperature: Int
    let sampleDate: Date
    let level: ThermalLevel
    var badge: CoolantBadge? = nil
    var outside: OutsideTemperature? = nil

    var appearance: CoolantBadge? {
        CoolantBadge.resolve(badge, temperature: temperature, alert: level)
    }

    // The widget is a dated snapshot. Its reloads are scheduled by WidgetKit.
    var expiration: Date { sampleDate.addingTimeInterval(60) }

    func isCurrent(at date: Date) -> Bool {
        date < expiration && date >= sampleDate.addingTimeInterval(-1)
    }
}

enum WidgetSnapshotStore {
    static var containerIsAvailable: Bool { file != nil }

    private static var file: URL? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "CarGaugeAppGroup") as? String else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appendingPathComponent("coolant-widget.json")
    }

    static func read() -> WidgetSnapshot? {
        guard let file, let data = try? Data(contentsOf: file),
              let snapshot = try? JSONDecoder().decode(WidgetSnapshot.self, from: data) else { return nil }
        #if !DEBUG
        guard snapshot.source == .vehicle else { return nil }
        #endif
        return snapshot
    }

    @discardableResult static func write(_ snapshot: WidgetSnapshot) -> Bool {
        guard let file, let data = try? JSONEncoder().encode(snapshot) else { return false }
        do {
            // A CarPlay session may continue when the driver locks an already-unlocked iPhone.
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            return false
        }
    }

    static func clear() -> Bool {
        guard let file else { return false }
        do {
            try FileManager.default.removeItem(at: file)
            return true
        } catch {
            return false
        }
    }
}
