import CarGaugeCore
import Foundation

@main struct CarGaugeSimulator {
    private enum ValidationError: Error { case expectedOutcomeMissing }

    @MainActor static func main() async throws {
        let argument = CommandLine.arguments.dropFirst().first ?? "warmup"
        guard let scenario = SimulationScenario(rawValue: argument) else {
            print("Usage: cargauge-simulator [\(SimulationScenario.allCases.map(\.rawValue).joined(separator: "|"))]")
            return
        }
        let transport = SimulatedTransport(scenario: scenario, latency: .zero)
        let client = ELM327Client(transport: transport)
        let expectedErrors: [SimulationScenario: OBDError] = [
            .disconnect: .disconnected, .reconnect: .disconnected, .missingCoolant: .noData,
            .invalidCoolant: .malformedResponse, .hangingAdapter: .timeout,
        ]
        var observedExpectedError = false
        var observedCritical = false
        var observedStop = false
        var observedFallback = false
        var monitor = OverheatMonitor()
        try await transport.connect()
        defer { transport.disconnect() }
        try await client.initialize()
        print("SIMULATOR • Hyundai Elantra HD / G4FC")
        for index in 0..<12 {
            do {
                let coolant = try await client.readCoolant()
                let snapshot = try await client.readSupplementary(source: .simulator, coolant: coolant)
                let level = monitor.update(coolant, at: Date())
                observedCritical = observedCritical || level == .critical
                observedStop = observedStop || snapshot.rpm?.value == 0
                observedFallback = observedFallback || (snapshot.voltage != nil && snapshot.voltageSource == .adapter)
                let rpm = snapshot.rpm.map { "\(Int($0.value)) rpm" } ?? "— rpm"
                let voltage = snapshot.voltage.map { "\($0.value) V [\(snapshot.voltageSource)]" } ?? "— V"
                print("\(index): \(Int(coolant.value)) °C, \(rpm), \(voltage) • \(level)")
            } catch {
                print("DISCONNECTED / stale: \(error.localizedDescription)")
                guard let expectedError = expectedErrors[scenario], (error as? OBDError) == expectedError else { throw error }
                observedExpectedError = true
                if scenario == .reconnect {
                    let restored = SimulatedTransport(scenario: .warmup, latency: .zero)
                    try await restored.connect()
                    defer { restored.disconnect() }
                    let resumed = ELM327Client(transport: restored)
                    try await resumed.initialize()
                    let reading = try await resumed.readCoolant()
                    print("RECONNECTED: \(Int(reading.value)) °C")
                }
                break
            }
        }
        guard expectedErrors[scenario] == nil || observedExpectedError,
              scenario != .overheat || observedCritical, scenario != .engineOff || observedStop,
              scenario != .noVoltagePID || observedFallback else {
            throw ValidationError.expectedOutcomeMissing
        }
    }
}
