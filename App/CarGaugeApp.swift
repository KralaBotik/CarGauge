import CarGaugeCore
import Foundation
import SwiftUI
import UIKit

@MainActor final class CarGaugeLaunchObserver: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        DashboardModel.shared.resumeMonitoringAtLaunch()
        return true
    }
}

@main struct CarGaugeApp: App {
    @UIApplicationDelegateAdaptor(CarGaugeLaunchObserver.self) private var launchObserver
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    @AppStorage("appearance") private var appearance: GaugeAppearance = .system
    @StateObject private var model: DashboardModel
    private let fixtureDate: Date?

    init() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--connected-dashboard-fixture") {
            let date = ProcessInfo.processInfo.arguments.contains("--outside-fixture-ecu")
                ? Date() : Date(timeIntervalSince1970: 1_700_000_000)
            fixtureDate = date
            if ProcessInfo.processInfo.arguments.contains("--extra-gauges-fixture") {
                UserDefaults.standard.register(defaults: ["dashboard.rpm": true, "dashboard.voltage": true])
            }
            let temperature = ProcessInfo.processInfo.arguments
                .first(where: { $0.hasPrefix("--coolant-fixture=") })
                .flatMap { Int($0.dropFirst("--coolant-fixture=".count)) } ?? 92
            _model = StateObject(wrappedValue: DashboardModel.preview(at: date, finalTemperature: temperature,
                custom: ProcessInfo.processInfo.arguments.contains("--custom-band-fixture") ? .longFixture : nil))
            return
        }
        #endif
        fixtureDate = nil
        _model = StateObject(wrappedValue: DashboardModel.shared)
    }

    var body: some Scene {
        WindowGroup {
            rootView.preferredColorScheme(appearance.scheme)
        }
    }

    @ViewBuilder private var rootView: some View {
        #if DEBUG && !CARGAUGE_BASIC
        if ProcessInfo.processInfo.arguments.contains("--glance-preview-fixture") {
            GlancePreviewFixture()
        } else {
            carGauge
        }
        #else
        carGauge
        #endif
    }

    private var carGauge: some View {
        CarGaugeShell(model: model, appearance: $appearance, isActive: scenePhase == .active, previewDate: fixtureDate)
            .environment(\.locale, fixtureDate == nil ? locale : Locale(identifier: "ru_RU"))
            .onChange(of: scenePhase, initial: true) { _, phase in
                if fixtureDate == nil {
                    model.sceneChanged(active: phase == .active, background: phase == .background)
                }
            }
    }
}

private enum GaugeDestination: Hashable {
    case diagnostics, settings, maintenance
}

struct CarGaugeShell: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: DashboardModel
    @Binding var appearance: GaugeAppearance
    let isActive: Bool
    var previewDate: Date?
    @StateObject private var navigation = InstrumentNavigation.shared
    @State private var section: GaugeMainSection = .instruments
    @State private var path: [GaugeDestination] = []
    #if DEBUG
    @State private var fixtureStarted = false
    @State private var fixtureReady = false
    #endif
    @State private var showsAdapterSetup = false
    @State private var showsServiceExport = false
    @State private var showsFuelCalibration = false
    @State private var serviceComparison: ServicingComparisonRequest?

    var body: some View {
        let palette = GaugePalette(scheme: colorScheme)
        VStack(spacing: 0) {
            #if DEBUG
            if fixtureReady && section == .instruments {
                Text("Тестовая история").accessibilityIdentifier("insights-ready")
            }
            #endif
            NavigationStack(path: $path) {
                sectionView
                    .navigationDestination(for: GaugeDestination.self) { destination in
                        switch destination {
                        case .settings: settingsPage
                        case .maintenance: maintenancePage
                        case .diagnostics:
                            GaugeDiagnosticsView(model: model, ble: model.ble)
                                .navigationTitle("Диагностика")
                                .navigationBarTitleDisplayMode(.inline)
                                .toolbar(.visible, for: .navigationBar)
                                .toolbarBackground(palette.canvas, for: .navigationBar)
                                .toolbarBackground(.visible, for: .navigationBar)
                        }
                    }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            GaugeNavigationBar(selection: section, select: selectSection, inSettings: path.first == .settings,
                               openSettings: { path = [.settings] })
        }
        .background(palette.canvas, ignoresSafeAreaEdges: .all)
        .sheet(isPresented: $showsAdapterSetup) {
            GaugeAdapterSetupView(model: model)
        }
        .onChange(of: navigation.revision) { _, _ in
            selectSection(.instruments)
            showsAdapterSetup = false
        }
        .task(id: isActive) {
            #if DEBUG
            if isActive, model.drive.isFixture, previewDate != nil, !fixtureStarted,
               ProcessInfo.processInfo.arguments.contains("--insights-fixture") {
                fixtureStarted = true
                let archive = model.drive.archive
                let now = Date()
                do {
                    try await archive.seedInsightsFixture(now: now)
                    try await archive.setOperatingPrice(rubles: 58.2, effective: now - 5_184_000)
                    try await archive.setOperatingPrice(rubles: 62.4, effective: now - 432_000)
                    _ = try await archive.applyMaintenance(.saveFill(MaintenanceFill(date: .init(now - 150),
                        odometer: .init(), litres: 20, unitPriceMinor: 6240, totalMinor: 124800,
                        fuel: "АИ-95", fullTank: true)))
                    fixtureReady = true
                } catch { assertionFailure(String(describing: error)) }
            }
            #endif
            guard isActive, previewDate == nil else { return }
            await model.drive.health.prepare()
            await model.drive.service.refresh()
        }
        .sheet(isPresented: $showsServiceExport) {
            VehicleReportSheet(archive: model.drive.archive, initialScope: .servicing)
        }
        .sheet(isPresented: $showsFuelCalibration) {
            DriveCalibrationView(drive: model.drive)
        }
        .sheet(item: $serviceComparison) {
            ServicingComparisonSheet(drive: model.drive, request: $0)
        }
        .tint(palette.accent)
        .environment(\.gaugePalette, palette)
    }

    @ViewBuilder private var sectionView: some View {
        switch section {
        case .instruments:
            DashboardView(model: model, previewDate: previewDate,
                          showHistory: { selectSection(.history) }, showAdapter: { showsAdapterSetup = true },
                          showDiagnostics: { path.append(.diagnostics) }, showMaintenance: { path.append(.maintenance) })
                .navigationTitle("Приборы")
                .toolbar(.hidden, for: .navigationBar)
        case .history:
            GaugeHistoryView(model: model)
                .navigationTitle("Поездки")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.visible, for: .navigationBar)
        case .totals:
            OperatingView(archive: model.drive.archive, isFixture: model.drive.isFixture)
                .navigationTitle("Итоги")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.visible, for: .navigationBar)
        case .passport:
            PassportView(drive: model.drive, showDiagnostics: { path.append(.diagnostics) })
                .navigationTitle("Паспорт")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.visible, for: .navigationBar)
        }
    }

    private var maintenancePage: some View {
            MaintenanceView(store: model.drive.service, openFuelCalibration: { showsFuelCalibration = true },
                            useFuelInterval: { interval in
                                let archive = model.drive.archive
                                let state = try await archive.calibrateFromJournal(startID: interval.start.id,
                                                                                  endID: interval.end.id,
                                                                                  attestsCoverage: true)
                                model.drive.settingCalibration(state)
                            }, compareRecord: { record, component in
                                serviceComparison = ServicingComparisonRequest(record: record, component: component)
                            }, portal: model.drive.service)
                .navigationTitle("Обслуживание")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.visible, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Поделиться отчётом", systemImage: "square.and.arrow.up") { showsServiceExport = true }
                            .accessibilityIdentifier("maintenance-export")
                    }
                }
    }

    private var settingsPage: some View {
            GaugeSettingsView(model: model, appearance: $appearance, isActive: isActive,
                              showAdapter: { showsAdapterSetup = true },
                              showDiagnostics: { path.append(.diagnostics) },
                              showMaintenance: { path.append(.maintenance) })
                .navigationTitle("Настройки")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.visible, for: .navigationBar)
    }

    private func selectSection(_ destination: GaugeMainSection) {
        path = []
        section = destination
    }
}

#if DEBUG
#Preview("Первое открытие") {
    CarGaugeShell(model: DashboardModel(), appearance: .constant(.light), isActive: true)
        .preferredColorScheme(.light)
}

#Preview("Поездка · тёмная") {
    let now = Date.now
    CarGaugeShell(model: .preview(at: now), appearance: .constant(.dark), isActive: true, previewDate: now)
        .preferredColorScheme(.dark)
}

#Preview("Перегрев · крупный текст") {
    let now = Date.now
    CarGaugeShell(model: .preview(at: now, finalTemperature: 118), appearance: .constant(.dark),
                  isActive: true, previewDate: now)
        .preferredColorScheme(.dark)
        .environment(\.dynamicTypeSize, .accessibility2)
}
#endif
