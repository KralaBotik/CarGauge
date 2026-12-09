import AppIntents
import Foundation

struct StartMonitoringIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Запустить приборы"
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @available(iOS 26, *)
    static var supportedModes: IntentModes { .background }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if CARGAUGE_APPLICATION
        try await DashboardModel.shared.startFromSystemControl()
        #else
        // LiveActivityIntent routes to the app process, which owns BLE.
        throw CocoaError(.featureUnsupported)
        #endif
        return .result()
    }
}
