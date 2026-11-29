import CarGaugeCore
import Foundation
import SwiftUI

@main struct CarGaugeApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    @AppStorage("appearance") private var appearance: GaugeAppearance = .system
    @State private var model: DashboardModel
    private let fixtureDate: Date?
    @State private var restoreStartupError: String?

    init() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--connected-dashboard-fixture") {
            let date = Date(timeIntervalSince1970: 1_700_000_000)
            fixtureDate = date
            _model = State(initialValue: DashboardModel.preview(at: date))
            return
        }
        #endif
        fixtureDate = nil
        #if DEBUG
        let shouldApplyRestoredSettings = !ProcessInfo.processInfo.arguments.contains { $0.hasPrefix("--") && $0.contains("fixture") }
        #else
        let shouldApplyRestoredSettings = true
        #endif
        if shouldApplyRestoredSettings {
            do {
                let file = URL.applicationSupportDirectory.appending(path: "CarGauge", directoryHint: .isDirectory)
                    .appending(path: "History.sqlite3")
                try TelemetryArchive.restorePendingPreferences(databaseAt: file, defaults: .standard)
            } catch { _restoreStartupError = State(initialValue: error.localizedDescription) }
        }
        _model = State(initialValue: DashboardModel())
    }

    var body: some Scene {
        WindowGroup {
            rootView
                .preferredColorScheme(appearance.scheme)
                .task(id: scenePhase) {
                    if scenePhase == .active { await TemporaryExportStore.shared.purgeExpired() }
                }
                .alert("Локальные данные требуют проверки", isPresented: Binding(
                    get: { restoreStartupError != nil }, set: { if !$0 { restoreStartupError = nil } }
                )) {
                    Button("Закрыть", role: .cancel) {}
                } message: {
                    Text(restoreStartupError ?? "")
                }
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
    case settings
}

struct CarGaugeShell: View {
    @Environment(\.colorScheme) private var colorScheme
    let model: DashboardModel
    @Binding var appearance: GaugeAppearance
    let isActive: Bool
    var previewDate: Date?
    @StateObject private var navigation = InstrumentNavigation.shared
    @State private var section: GaugeMainSection = .instruments
    @State private var path: [GaugeDestination] = []
    @State private var showsAdapterSetup = false
    @State private var showsServiceExport = false
    @State private var serviceComparison: ServicingComparisonRequest?

    var body: some View {
        let palette = GaugePalette(scheme: colorScheme)
        VStack(spacing: 0) {
            NavigationStack(path: $path) {
                sectionView
                    .navigationDestination(for: GaugeDestination.self) { destination in
                        switch destination {
                        case .settings:
                            GaugeSettingsView(model: model, appearance: $appearance, isActive: isActive,
                                              showAdapter: { showsAdapterSetup = true })
                                .navigationTitle("Настройки")
                                .navigationBarTitleDisplayMode(.inline)
                                .toolbar(.visible, for: .navigationBar)
                                .toolbarBackground(palette.canvas, for: .navigationBar)
                                .toolbarBackground(.visible, for: .navigationBar)
                        }
                    }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            GaugeNavigationBar(selection: section, select: selectSection)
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
            guard isActive, previewDate == nil else { return }
            await model.drive.health.prepare()
            await model.drive.service.refresh()
        }
        .sheet(isPresented: $showsServiceExport) {
            VehicleReportSheet(archive: model.drive.archive, initialScope: .servicing)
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
                          showDiagnostics: { selectSection(.diagnostics) }, showMaintenance: { selectSection(.maintenance) },
                          showSettings: { path.append(.settings) })
                .toolbar(.hidden, for: .navigationBar)
        case .history:
            GaugeHistoryView(model: model)
                .navigationTitle("Поездки")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.visible, for: .navigationBar)
                .toolbar { settingsItem }
        case .diagnostics:
            GaugeDiagnosticsRoute(model: model)
                .navigationTitle("Диагностика")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.visible, for: .navigationBar)
                .toolbarBackground(GaugePalette(scheme: colorScheme).canvas, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
                .toolbar { settingsItem }
        case .maintenance:
            MaintenanceView(store: model.drive.service, compareRecord: { record, component in
                serviceComparison = ServicingComparisonRequest(record: record, component: component)
            }, portal: model.drive.service)
                .navigationTitle("Гараж")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.visible, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Поделиться отчётом", systemImage: "square.and.arrow.up") { showsServiceExport = true }
                            .accessibilityIdentifier("maintenance-export")
                    }
                    settingsItem
                }
        }
    }

    private var settingsItem: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button("Настройки", systemImage: "gearshape") { path.append(.settings) }
                .accessibilityIdentifier("settings-nav")
        }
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
