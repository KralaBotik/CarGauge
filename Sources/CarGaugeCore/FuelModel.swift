import Foundation

public struct FuelRate: Codable, Equatable, Sendable {
    public static let method = "g4fc-speed-density-closed-loop-v1"
    public let litresPerHour: Double
    public let baseLitresPerHour: Double
    public let calibration: Double
    public let validUntil: Double?

    init(litresPerHour: Double, baseLitresPerHour: Double, calibration: Double, validUntil: Double? = nil) {
        self.litresPerHour = litresPerHour
        self.baseLitresPerHour = baseLitresPerHour
        self.calibration = calibration
        self.validUntil = validUntil
    }

    public func litresPer100km(speed: Double?) -> Double? {
        guard let speed, speed.isFinite, speed > 0 else { return nil }
        return litresPerHour * 100 / speed
    }
}

public enum SpeedDensity {
    // References from Kılıç & Önler, Applied Sciences 16 (2026), §§2.4–2.5.
    // These are modelling assumptions. VE is not a Hyundai calibration.
    public static let displacementM3 = 0.001591
    public static let referenceVE = 0.85
    public static let referenceAFR = 14.7
    public static let fuelDensityKGPerLitre = 0.740
    public static let dryAirGasConstant = 287.05

    public static func estimate(readings: [DriveSignal: DriveReading], at now: Double,
                                targetProfile: Bool, calibration: Double = 1) -> FuelRate? {
        guard targetProfile, calibration.isFinite, calibration > 0,
              let rpm = fresh(.rpm, in: readings, at: now, age: 3), rpm > 0,
              let map = fresh(.map, in: readings, at: now, age: 3), map > 0,
              let intake = fresh(.intake, in: readings, at: now, age: 25),
              let status = readings[.fuelStatus], status.isFresh(at: now, within: 5), status.bytes == [2, 0] else {
            return nil
        }
        if let lambda = fresh(.commandedLambda, in: readings, at: now, age: 12),
           !(0.97...1.03).contains(lambda) { return nil }
        let kelvin = intake + 273.15
        guard kelvin > 0 else { return nil }
        let airKGPerSecond = map * 1000 / (dryAirGasConstant * kelvin)
            * displacementM3 * rpm * referenceVE / 120
        let base = airKGPerSecond * 3600 / (referenceAFR * fuelDensityKGPerLitre)
        let corrected = base * calibration
        guard corrected.isFinite, base > 0 else { return nil }
        let limits: [(DriveSignal, Double)] = [(.rpm, 3), (.map, 3), (.fuelStatus, 5), (.intake, 25)]
        let expires = limits.compactMap { signal, age in readings[signal].map { $0.monotonic + age } }.min()
        return FuelRate(litresPerHour: corrected, baseLitresPerHour: base, calibration: calibration, validUntil: expires)
    }

    private static func fresh(_ signal: DriveSignal, in readings: [DriveSignal: DriveReading],
                              at now: Double, age: Double) -> Double? {
        guard let reading = readings[signal], reading.isFresh(at: now, within: age),
              let value = reading.value, value.isFinite else { return nil }
        return value
    }
}

/// Two coherent running-engine observations are required for a bounded estimate of start.
public struct EngineStartEvidence: Sendable {
    private var first: DriveReading?
    public init() {}

    public mutating func observe(_ reading: DriveReading?, rpm: DriveReading?) -> Date? {
        guard let reading, reading.signal == .runTime, reading.quality == .received,
              let value = reading.value, (1..<65535).contains(value),
              let rpm, rpm.isFresh(at: max(rpm.monotonic, reading.monotonic), within: 4),
              abs(rpm.monotonic - reading.monotonic) <= 4, let speed = rpm.value, speed > 0 else {
            first = nil
            return nil
        }
        guard let preceding = first, let old = preceding.value else {
            first = reading
            return nil
        }
        let elapsed = reading.monotonic - preceding.monotonic
        guard elapsed > 0 else { return nil }
        first = reading
        guard elapsed <= 30, value > old, abs((value - old) - elapsed) <= 2,
              abs(reading.timestamp.timeIntervalSince(preceding.timestamp) - elapsed) <= 2 else { return nil }
        return preceding.timestamp.addingTimeInterval(-old)
    }
}

/// Links the runtime counter to observed engine boundaries in a single BLE link.
public struct EngineStartTracker: Sendable {
    private var evidence = EngineStartEvidence()
    private var previousRuntime: Double?
    private var previousZero: Double?
    public private(set) var estimate: Date?

    public init() {}

    /// Returns true when the counter falls during what had been one running period.
    public mutating func update(runtime: DriveReading?, rpm: DriveReading?, at now: Double) -> Bool {
        if rpm?.quality == .received, rpm?.value == 0 {
            if let previousZero, now > previousZero, now - previousZero <= TripInterval.maximumGap {
                previousRuntime = nil
            }
            previousZero = now
            evidence = EngineStartEvidence()
            estimate = nil
            return false
        }
        previousZero = nil
        guard let runtime else { return false }
        guard runtime.quality == .received, let value = runtime.value else {
            _ = evidence.observe(runtime, rpm: rpm)
            return false
        }
        let reset = previousRuntime.map { value < $0 } ?? false
        if reset {
            evidence = EngineStartEvidence()
            estimate = nil
        }
        previousRuntime = value
        if let result = evidence.observe(runtime, rpm: rpm) { estimate = result }
        return reset
    }
}

/// Live-session gate. Never reuse samples across an observed fuel-mode
/// transition, even on the second and later frames after that transition.
public struct FuelObservationGate: Sendable {
    private var mode: [UInt8]?
    private var boundary: Double?
    private var lastStatus: Double?

    public init() {}

    public mutating func engineBoundary(at time: Double) {
        boundary = time
        mode = nil
        lastStatus = nil
    }

    public mutating func update(_ readings: [DriveSignal: DriveReading], now: Double,
                                profile: Bool, lambdaRequired: Bool, calibration: Double?) -> FuelRate? {
        guard let status = readings[.fuelStatus], status.isFresh(at: now, within: DriveSignal.fuelStatus.pollDeadline)
        else {
            if mode != nil { boundary = now; mode = nil }
            return nil
        }
        if let previous = lastStatus, status.monotonic < previous { return nil }
        if let boundary, status.monotonic < boundary { return nil }
        if lastStatus != nil, mode != status.bytes { boundary = status.monotonic }
        if let prior = lastStatus, status.monotonic - prior > DriveSignal.fuelStatus.pollDeadline {
            boundary = status.monotonic
        }
        lastStatus = status.monotonic
        mode = status.bytes
        guard let calibration, mode == [2, 0] else { return nil }
        var required: [DriveSignal] = [.map, .rpm, .intake, .fuelStatus]
        if lambdaRequired { required.append(.commandedLambda) }
        for signal in required {
            guard let item = readings[signal], item.isFresh(at: now, within: signal.pollDeadline),
                  item.monotonic >= (boundary ?? -.infinity) else { return nil }
        }
        if lambdaRequired {
            guard let value = readings[.commandedLambda]?.value, (0.97...1.03).contains(value) else { return nil }
        }
        guard let rate = SpeedDensity.estimate(readings: readings, at: now, targetProfile: profile,
                                               calibration: calibration) else { return nil }
        let expiry = required.compactMap { signal in readings[signal].map { $0.monotonic + signal.pollDeadline } }.min()
        return FuelRate(litresPerHour: rate.litresPerHour, baseLitresPerHour: rate.baseLitresPerHour,
                        calibration: rate.calibration, validUntil: expiry)
    }
}
