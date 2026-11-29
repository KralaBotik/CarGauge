import Foundation

public struct VehicleBackupPreferences: Codable, Equatable, Sendable {
    private struct Adapter: Codable {
        let id: UUID
        let name: String?
    }

    private var appearance: String?
    private var autoConnect: Bool?
    private var autoLiveActivity: Bool?
    private var notifyDiagnostics: Bool?
    private var diagnosticCriticalOnly: Bool?
    private var thermalThresholds: Data?
    private var visibleSignals: [UInt8]?
    private var verifiedAdapter: Data?
    private var legacyAdapter: UUID?
    private var confirmedVehicleProfile: VehicleProfile?

    public init(defaults: UserDefaults) {
        func boolean(_ key: String) -> Bool? {
            defaults.object(forKey: key) == nil ? nil : defaults.bool(forKey: key)
        }
        appearance = defaults.string(forKey: "appearance")
        autoConnect = boolean("autoConnect")
        autoLiveActivity = boolean("autoLiveActivity")
        notifyDiagnostics = boolean("notifyDiagnostics")
        diagnosticCriticalOnly = boolean("diagnosticCriticalOnly")
        thermalThresholds = defaults.data(forKey: "thermalThresholds")
        visibleSignals = (defaults.array(forKey: "carGauge-visible-signals-v1") as? [Int])?.compactMap(UInt8.init(exactly:))
        verifiedAdapter = defaults.data(forKey: "verifiedOBDAdapter")
        legacyAdapter = defaults.string(forKey: "selectedBLEPeripheral").flatMap(UUID.init(uuidString:))
        confirmedVehicleProfile = defaults.string(forKey: "confirmedVehicleProfileID").flatMap(VehicleProfile.init(rawValue:))
    }

    func validate() throws {
        if let appearance, !["system", "light", "dark"].contains(appearance) {
            throw VehicleBackupError.invalidPreferences
        }
        if let thermalThresholds {
            guard thermalThresholds.count <= 512,
                  let thresholds = try? JSONDecoder().decode(ThermalThresholds.self, from: thermalThresholds),
                  thresholds.setting(.operating, to: thresholds.operating) != nil,
                  thresholds.setting(.warning, to: thresholds.warning) != nil,
                  thresholds.setting(.critical, to: thresholds.critical) != nil else {
                throw VehicleBackupError.invalidPreferences
            }
        }
        if let visibleSignals, visibleSignals.count > 64 {
            throw VehicleBackupError.invalidPreferences
        }
        if let verifiedAdapter {
            guard verifiedAdapter.count <= 1_024,
                  let adapter = try? JSONDecoder().decode(Adapter.self, from: verifiedAdapter),
                  adapter.name.map({ $0.count <= 128 }) ?? true else {
                throw VehicleBackupError.invalidPreferences
            }
        }
    }

    func apply(to defaults: UserDefaults) {
        defaults.set(appearance, forKey: "appearance")
        defaults.set(autoConnect, forKey: "autoConnect")
        defaults.set(autoLiveActivity, forKey: "autoLiveActivity")
        defaults.set(notifyDiagnostics, forKey: "notifyDiagnostics")
        defaults.set(diagnosticCriticalOnly, forKey: "diagnosticCriticalOnly")
        defaults.set(thermalThresholds, forKey: "thermalThresholds")
        defaults.set(visibleSignals?.map(Int.init), forKey: "carGauge-visible-signals-v1")
        defaults.set(verifiedAdapter, forKey: "verifiedOBDAdapter")
        defaults.set(legacyAdapter?.uuidString, forKey: "selectedBLEPeripheral")
        defaults.set(confirmedVehicleProfile?.rawValue, forKey: "confirmedVehicleProfileID")
        // A confirmed live adapter/protocol belongs to the current installation.
        defaults.removeObject(forKey: "confirmedVehicleConnection")
    }
}
