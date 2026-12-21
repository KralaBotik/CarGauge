public enum Option: Sendable { case alert, sound }
public enum Sound: Sendable { case `default` }
public struct Settings: Sendable {
  public enum Authorization: Sendable { case authorized, provisional, denied }
  public var authorizationStatus: Authorization = .denied
}
public final class UNMutableNotificationContent {
  public var title = ""
  public var body = ""
  public var sound: Sound?
  public init() {}
}
public struct UNNotificationRequest: Sendable {
  public init(identifier: String, content: UNMutableNotificationContent, trigger: Bool?) {}
}
public struct UNUserNotificationCenter: Sendable {
  public static func current() -> Self { .init() }
  public func notificationSettings() async -> Settings { Settings() }
  public func requestAuthorization(options: [Option]) async throws -> Bool { false }
  public func add(_ request: UNNotificationRequest) async throws {}
}
