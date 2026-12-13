import AppIntents
import Combine
import Foundation

@MainActor
final class InstrumentNavigation: ObservableObject {
    static let shared = InstrumentNavigation()
    @Published private(set) var revision = 0

    func showInstruments() { revision &+= 1 }
}

struct OpenInstrumentsIntent: AppIntent {
    static let title: LocalizedStringResource = "Открыть приборы"
    static let description = IntentDescription("Показывает приборы CarGauge. Если включено автоподключение, приложение использует сохранённый адаптер.")

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @available(*, deprecated)
    static var openAppWhenRun: Bool { true }

    @MainActor
    func perform() async throws -> some IntentResult {
        InstrumentNavigation.shared.showInstruments()
        return .result()
    }
}

/// Can be selected in a personal automation. The system invokes perform();
/// the Bluetooth delegate must never call it to manufacture permission.
struct ResumeTripIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Возобновить поездку"
    static let description = IntentDescription("При подключении CarPlay проверить сохранённый адаптер и запустить разрешённую карточку после получения показаний. Не снимает ручную паузу.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @available(iOS 26, *)
    static var supportedModes: IntentModes { .background }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await DashboardModel.shared.resumeFromTripSignal()
        return .result()
    }
}

struct CarGaugeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ResumeTripIntent(),
            phrases: ["Возобнови поездку в \(.applicationName)"],
            shortTitle: "Возобновить поездку",
            systemImageName: "car.fill"
        )
        AppShortcut(
            intent: OpenInstrumentsIntent(),
            phrases: ["Открой приборы в \(.applicationName)"],
            shortTitle: "Открыть приборы",
            systemImageName: "gauge.with.dots.needle.33percent"
        )
    }
}
