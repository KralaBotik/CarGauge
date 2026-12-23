#if DEBUG
import Foundation

extension TelemetryArchive {
    /// DEBUG only. Caller must supply a separate, disposable fixture archive.
    public func seedInsightsFixture(now: Date) throws {
        guard try database().scalar("SELECT 1 FROM trip LIMIT 1") == nil else { return }
        for day in (0..<21).reversed() {
            try Task.checkCancellation()
            let start = now.addingTimeInterval(-130 - Double(day) * 86_400)
            let owner = UUID()
            let variation = day % 3
            for index in 0...62 {
                let elapsed = Double(index * 2)
                let stamp = start + elapsed
                let idle = index < 24
                let stopped = index >= 61
                let changed = day < 3 && idle
                let rpm = stopped ? 0.0 : (idle ? 790 : 2_100) + Double(index % 4) * 7
                let speed = idle || stopped ? 0.0 : Double(33 + (index + day) % 10)
                let pressure = Double((idle ? 32 : 54) + variation + (changed ? 9 : 0))
                let correction = Double(variation + (changed ? 11 : 0))
                let values: [(DriveSignal, Double)] = [
                    (.coolant, Double(87 + variation)), (.rpm, rpm), (.speed, speed), (.map, pressure),
                    (.load, idle ? 19 : 37), (.shortTrim, Double(index % 6) - 2), (.longTrim, correction),
                    (.fuelStatus, 2), (.commandedLambda, 1), (.intake, Double(15 + variation)),
                    (.adapterVoltage, 14.2), (.runTime, 360 + elapsed)
                ]
                let readings = values.map { signal, value in
                    DriveReading(signal: signal, value: value, bytes: signal == .fuelStatus ? [2,0] : [],
                                 timestamp: stamp, monotonic: elapsed)
                }
                let rate = SpeedDensity.estimate(readings: Dictionary(uniqueKeysWithValues: readings.map { ($0.signal, $0) }),
                                                 at: elapsed, targetProfile: true)
                let frame = TripFrame(timestamp: stamp, monotonic: elapsed, readings: readings, rpm: rpm, speed: speed,
                                      fuel: rate, estimatedEngineStart: start - 360, connectedAt: start)
                try record(owner: owner, frame: frame)
            }
            try end(owner: owner, reason: "engine_stopped")
        }
    }
}
#endif
