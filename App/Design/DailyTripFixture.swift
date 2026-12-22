#if DEBUG
import CarGaugeCore
import Foundation

extension TelemetryArchive {
    // Only called on a temporary fixture database. This is a layout stress test,
    // not a reconstruction of the owner's missing or unobserved samples.
    func seedLongTripForUITest() throws {
        guard try recentTrips(before: nil, limit: 1).isEmpty else { return }
        let owner = UUID()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let gaps = [480...515, 1400...1415, 2130...2160, 3150...3170]
        for seconds in Array(stride(from: 0, to: 3467, by: 3)) + [3467] {
            if gaps.contains(where: { $0.contains(seconds) }) { continue }
            let t = Double(seconds)
            let date = start + t
            let idle = (750...2560).contains(seconds)
            let rpm = idle ? 800.0 : 1850 + 500 * sin(t / 24)
            let speed = idle ? 0.0 : 31 + 16 * sin(t / 54)
            let temperature = (50 + min(26, t / 24) + min(9, max(0, t - 2450) / 42) + 2 * sin(t / 84)).rounded()
            func sample(_ signal: DriveSignal, _ value: Double, _ bytes: [UInt8] = []) -> DriveReading {
                DriveReading(signal: signal, value: value, bytes: bytes, timestamp: date, monotonic: t)
            }
            var readings = [sample(.coolant, temperature), sample(.speed, speed), sample(.rpm, rpm),
                            sample(.intake, 15, [55]), sample(.map, idle ? 32 : 46), sample(.fuelStatus, 2, [2, 0])]
            if seconds.isMultiple(of: 30) {
                let ambient = seconds < 1800 ? -18.0 : -20.0
                readings.append(sample(.ambient, ambient, [UInt8(ambient + 40)]))
            }
            let input = Dictionary(uniqueKeysWithValues: readings.map { ($0.signal, $0) })
            let fuel = SpeedDensity.estimate(readings: input, at: t, targetProfile: true)
            var frame = TripFrame(timestamp: date, monotonic: t, readings: readings,
                       rpm: rpm, speed: speed, fuel: fuel, estimatedEngineStart: start - 836, connectedAt: start)
            frame.outside = OutsideTemperature(celsius: -24, date: start + floor(t / 900) * 900,
                                                source: .city, city: "Миасс")
            try record(owner: owner, frame: frame)
        }
        try end(owner: owner, reason: "fixture")
    }
}
#endif
