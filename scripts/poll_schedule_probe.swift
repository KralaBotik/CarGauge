// Compile with the debug CarGaugeCore package objects. See docs/CORE_CORRECTNESS_094.md.
import CarGaugeCore
import Foundation

private struct Sample {
    let started: Double
    let duration: Double
    let failure: String?
    var received: Double { started + duration }
}

@main struct PollScheduleProbe {
    static func main() {
        print("scenario,pid,attempts,received,first_s,max_gap_s,p50_ms,p95_ms,fresh_pct,missed")
        for slots in [1, 2, 3] {
            for cycles in [300, 3000] { measure(slots: slots, cycles: cycles, faults: false) }
        }
        measure(slots: 2, cycles: 3000, faults: true)
    }

    private static func measure(slots: Int, cycles: Int, faults: Bool) {
        var plan = VehiclePollPlan()
        let channels: [DriveSignal] = [.coolant, .rpm, .map, .speed, .fuelStatus, .intake, .runTime, .commandedLambda]
        var samples: [DriveSignal: [Sample]] = [:]
        var now = 0.0
        var random: UInt64 = 94
        func activateMasks() {
            plan.record(page: .pids01To20, bits: 0xBE3EB813)
            plan.record(page: .pids21To40, bits: 0x80058011)
            plan.record(page: .pids41To60, bits: 0xBC000000)
        }
        func jitter() -> Double {
            random = random &* 6364136223846793005 &+ 1
            return Double((random >> 32) % 100) / 1000
        }
        activateMasks()
        for turn in 0..<cycles {
            let start = now
            let cycle = (faults && turn >= 1000 && turn < 2000) ? 2.55 : 1.4
            var timeBudget = (faults && turn >= 1000 && turn < 2000) ? 0.22 : 0.20 * Double(slots) + 0.001
            for signal in [DriveSignal.coolant, .rpm] {
                let delay = faults ? 0.10 + jitter() : 0.10
                samples[signal, default: []].append(.init(started: now, duration: delay, failure: nil))
                now += delay
            }
            if faults && turn % 120 == 30 { // A measured slot reserved for a manual scan.
                let duration = 0.115 + jitter()
                now += duration
                timeBudget = max(0, timeBudget - duration)
            }
            let deadline = now + timeBudget
            let schedule = plan.next(at: now, background: !faults || turn % 600 >= 300, timeBudget: timeBudget)
            var linkLost = false
            for signal in schedule {
                let cost = plan.expectedCost(for: signal)
                guard !linkLost, cost <= deadline - now + 0.000_001 else { plan.deferPlanned(signal); continue }
                plan.started(signal, at: now)
                let timeout = faults && turn % 119 == 15 && signal == schedule.first
                let noData = faults && (signal == .ambient || (signal == .fuelStatus && turn % 17 == 0))
                let duration = timeout ? 2.0 : faults ? (signal == .intake ? 0.21 : 0.09) + jitter() : 0.20
                samples[signal, default: []].append(.init(started: now, duration: duration,
                    failure: timeout ? "timeout" : noData ? "no_data" : nil))
                now += duration
                plan.observedCost(duration, for: signal)
                plan.completed(signal, at: now, received: !timeout && !noData)
                linkLost = timeout
            }
            if linkLost {
                now += 0.75
                plan = VehiclePollPlan()
                activateMasks()
            }
            now = max(now, start + cycle)
        }
        for signal in channels {
            let points = samples[signal, default: []]
            let confirmed = points.filter { $0.failure == nil }.map(\.received)
            let latency = points.map { $0.duration * 1000 }.sorted()
            let gaps = zip(confirmed.dropFirst(), confirmed).map { $0 - $1 }
            let fresh = points.enumerated().reduce(0.0) { total, item in
                let (index, point) = item
                guard point.failure == nil else { return total }
                let next = (index + 1 < points.count) ? points[index + 1].received : now
                return total + min(signal.pollDeadline, max(0, next - point.received))
            }
            let reasons = [
                (confirmed.isEmpty || fresh < now - (confirmed.first ?? 0) - 0.001) ? "budget_or_spacing" : nil,
                points.contains { $0.failure == "timeout" } ? "timeout" : nil,
                points.contains { $0.failure == "no_data" } ? "no_data" : nil
            ].compactMap { $0 }.joined(separator: "+")
            func formatted(_ number: Double?) -> String { number.map { String(format: "%.3f", $0) } ?? "-" }
            func percentile(_ fraction: Double) -> Double? {
                latency.isEmpty ? nil : latency[Int((Double(latency.count - 1) * fraction).rounded())]
            }
            let name = faults ? "mixed-\(cycles)" : "\(slots)-slots-\(cycles)"
            print([name, signal.command, String(points.count), String(confirmed.count), formatted(confirmed.first),
                   formatted(gaps.max()), formatted(percentile(0.5)), formatted(percentile(0.95)),
                   formatted(100 * fresh / now), reasons].joined(separator: ","))
        }
    }
}
