import Foundation

/// Exactly one optional read AFTER the frame and live decisions have been
/// published. It never competes for the three regular slots or feeds the
/// period estimator. Transfer once into the next frame with its real offset.
public struct PassportPollWindow: Sendable {
    private static let channels: [(DriveSignal, Double)] = [
        (.load, 5.5), (.shortTrim, 9.5), (.longTrim, 13.5), (.oxygen1, 17.5), (.oxygen2, 17.5)
    ]
    private struct Mode: Equatable, Sendable {
        let motion: Int
        let rpmBand: Int
    }
    private var mode: Mode?
    private var pending: DriveReading?
    private var issued: DriveSignal?
    private var lastAttempt: [DriveSignal: Double] = [:]
    private var disabledUntil: [DriveSignal: Double] = [:]
    private var failures: [DriveSignal: Int] = [:]
    private var latency: [DriveSignal: Double] = [:]
    private var pausedUntil = -Double.infinity
    private var lastTimeout = -Double.infinity
    private var lastLoad: Double?

    public init() {}

    public mutating func resetLink() {
        mode = nil
        issued = nil
        pending = nil
        lastAttempt.removeAll()
        lastLoad = nil
        // Do not renew a failing sensor's allowance on reconnect.
    }

    private static func context(_ inputs: [DriveSignal: DriveReading], at now: Double) -> Mode? {
        func recent(_ key: DriveSignal) -> Double? {
            guard let item = inputs[key], item.isFresh(at: now, within: key.pollDeadline),
                  let value = item.value, value.isFinite else { return nil }
            return value
        }
        guard let rpm = recent(.rpm), (500...16384).contains(rpm),
              let speed = recent(.speed), (0...255).contains(speed),
              let coolant = recent(.coolant), (-40..<Double(ThermalThresholds.standard.warning)).contains(coolant)
        else { return nil }
        if speed == 0 { return Mode(motion: 0, rpmBand: rpm < 1200 ? 0 : 1) }
        guard speed >= 10 else { return nil }
        return Mode(motion: speed < 50 ? 1 : speed < 90 ? 2 : 3, rpmBand: Int(rpm) / 1000)
    }

    private static func closed(_ inputs: [DriveSignal: DriveReading], at time: Double) -> Bool {
        guard let status = inputs[.fuelStatus] else { return false }
        return status.isFresh(at: time, within: DriveSignal.fuelStatus.pollDeadline)
            && status.bytes == [2, 0] && status.value == 2
    }

    public mutating func next(at now: Double, until deadline: Double, plan: VehiclePollPlan,
                              budget: DrivePollBudget, inputs: [DriveSignal: DriveReading]) -> DriveSignal? {
        guard issued == nil, pending == nil, plan.isTargetProfile, now >= pausedUntil,
              let context = Self.context(inputs, at: now) else { return nil }
        let mixture = Self.closed(inputs, at: now) && (inputs[.coolant]?.value ?? -40) >= 75
        let left = deadline - now
        var choice: DriveSignal?
        var best = -Double.infinity
        for (sensor, cadence) in Self.channels {
            guard plan.supports(sensor), now >= (disabledUntil[sensor] ?? -.infinity),
                  sensor == .load || mixture else { continue }
            let cost = max(budget.secondaryPrediction, latency[sensor] ?? 0.20)
            // Preserve a scheduling margin for the next temperature request.
            guard left >= 0.10 + cost * 1.18 else { continue }
            let age = now - (lastAttempt[sensor] ?? -.infinity)
            guard age >= cadence else { continue }
            if sensor == .load && !mixture && now - (lastLoad ?? -.infinity) >= 8 {
                choice = sensor
                break
            }
            let score = age / cadence
            if score > best { best = score; choice = sensor }
        }
        if let choice {
            issued = choice
            mode = context
            lastAttempt[choice] = now
        }
        return choice
    }

    public mutating func finish(_ reading: DriveReading, started: Double, until deadline: Double) {
        let signal = reading.signal
        guard issued == signal else { return }
        issued = nil
        let cost = reading.monotonic - started
        guard cost >= 0, cost.isFinite else { return }
        latency[signal] = max(cost, (latency[signal] ?? cost) * 0.8)
        if reading.monotonic > deadline || cost > 0.55 {
            pausedUntil = reading.monotonic + 30
            disabledUntil[signal] = reading.monotonic + 120
            latency[signal] = nil
        }
        if reading.quality == .received, reading.value?.isFinite == true {
            failures[signal] = 0
            if signal == .load { lastLoad = reading.monotonic }
        } else {
            let count = min(3, (failures[signal] ?? 0) + 1)
            failures[signal] = count
            let retry = reading.monotonic + [30.0, 120, 600][count - 1]
            disabledUntil[signal] = max(retry, disabledUntil[signal] ?? -.infinity)
        }
        pending = reading
    }

    /// The client must still retire a desynchronised transport. A second
    /// timeout disables all optional probes for the rest of the drive budget.
    public mutating func interrupted(at now: Double) {
        if let issued { disabledUntil[issued] = now + 1800 }
        pausedUntil = max(pausedUntil, now + (now - lastTimeout < 1800 ? 14400 : 120))
        lastTimeout = now
        resetLink()
    }

    public mutating func take(at now: Double, inputs: [DriveSignal: DriveReading],
                              frame: [DriveReading], reset: Bool) -> DriveReading? {
        defer { pending = nil }
        guard !reset, let sample = pending, let mode, sample.monotonic <= now,
              now - sample.monotonic <= 3.5,
              !frame.contains(where: { $0.signal == sample.signal }),
              frame.contains(where: { $0.signal == .speed && $0.quality == .received }),
              frame.contains(where: { $0.signal == .rpm && $0.quality == .received }),
              Self.context(inputs, at: now) == mode,
              sample.signal == .load || Self.closed(inputs, at: now) else { return nil }
        return sample
    }
}
