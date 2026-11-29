import Foundation

public enum FuelMeasurementMethod: String, Codable, Sendable {
    case direct, documentedInjection, massAirflow, speedDensity

    public var isMeasured: Bool { self == .direct }
}

public struct FuelRateProvenance: Codable, Equatable, Sendable {
    public let method: FuelMeasurementMethod
    public let version: Int
    public let sampledAt: Double
    public let useOfCommandedLambda: Bool
    public var modeBoundary: Double? = nil

    public var key: String {
        method == .speedDensity ? "g4fc-speed-density-closed-loop-v\(version)" : "\(method.rawValue)-v\(version)"
    }
}

public struct FuelRate: Codable, Equatable, Sendable {
    public static let method = "g4fc-speed-density-closed-loop-v1"
    public let litresPerHour: Double
    public let baseLitresPerHour: Double
    public let calibration: Double
    public let validUntil: Double?
    public let provenance: FuelRateProvenance?

    init(litresPerHour: Double, baseLitresPerHour: Double, calibration: Double, validUntil: Double? = nil,
         provenance: FuelRateProvenance? = nil) {
        self.litresPerHour = litresPerHour
        self.baseLitresPerHour = baseLitresPerHour
        self.calibration = calibration
        self.validUntil = validUntil
        self.provenance = provenance
    }

    public var modelKey: String { provenance?.key ?? Self.method }

    public func litresPer100km(speed: Double?) -> Double? {
        guard let speed, speed.isFinite, speed > 0 else { return nil }
        return litresPerHour * 100 / speed
    }
}

/// Holds the most recent fuel-mode boundary independently of the previous frame.
public struct FuelModelSession: Sendable {
    private var lastMode: DriveReading?
    public private(set) var modeBoundary: Double?

    public init() {}

    public mutating func evaluate(readings: [DriveSignal: DriveReading], at time: Double,
                                  targetProfile: Bool, calibration: Double = 1,
                                  linkFailure: FuelRejection? = nil,
                                  previousReadings: [DriveSignal: DriveReading]? = nil,
                                  commandedLambdaAvailable: Bool? = nil) -> FuelEvaluation {
        if let status = readings[.fuelStatus], status.monotonic <= time,
           lastMode.map({ status.monotonic > $0.monotonic }) ?? true {
            if let lastMode, status.quality != lastMode.quality || status.bytes != lastMode.bytes {
                modeBoundary = status.monotonic
            }
            lastMode = status
        }
        return SpeedDensity.evaluate(readings: readings, at: time, targetProfile: targetProfile,
            calibration: calibration, linkFailure: linkFailure, previousReadings: previousReadings,
            commandedLambdaAvailable: commandedLambdaAvailable, modeBoundary: modeBoundary)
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

    private static let limits: [(DriveSignal, Double)] =
        [DriveSignal.rpm, .map, .intake, .fuelStatus, .commandedLambda, .speed].compactMap { signal in
            VehicleParameterRegistry.parameter(signal).fuelInputAge.map { (signal, $0) }
        }
    static let loadSkew = 2.0
    // These conservative software guards describe sampling uncertainty, not Hyundai thresholds.
    static let transientSkew = 0.35
    static let loadTransitionFraction = 0.20
    public static let modelVersion = 3
    public static let modelKey = "g4fc-speed-density-closed-loop-v\(modelVersion)"

    public static func estimate(readings: [DriveSignal: DriveReading], at now: Double,
                                targetProfile: Bool, calibration: Double = 1) -> FuelRate? {
        evaluate(readings: readings, at: now, targetProfile: targetProfile, calibration: calibration).rate
    }

    public static func evaluate(readings: [DriveSignal: DriveReading], at now: Double,
                                targetProfile: Bool, calibration: Double = 1,
                                linkFailure: FuelRejection? = nil,
                                previousReadings: [DriveSignal: DriveReading]? = nil,
                                commandedLambdaAvailable: Bool? = nil,
                                modeBoundary: Double? = nil) -> FuelEvaluation {
        let inputs = limits.map { signal, limit in
            let reading = readings[signal]
            return FuelInputAge(signal: signal, pid: signal.command,
                                ageSeconds: reading.flatMap { now.isFinite && $0.monotonic.isFinite ? now - $0.monotonic : nil },
                                freshnessLimit: limit,
                                quality: reading?.quality,
                                fresh: reading?.isFresh(at: now, within: limit) == true)
        }
        let mode = readings[.fuelStatus].map(\.bytes)
        let rpm = readings[.rpm]
        let map = readings[.map]
        let intake = readings[.intake]
        let skew = rpm.flatMap { r in map.map { abs(r.monotonic - $0.monotonic) } }.flatMap { $0.isFinite ? $0 : nil }
        func rejected(_ reason: FuelRejection, signals: [DriveSignal] = []) -> FuelEvaluation {
            .init(rate: nil, coherentSpeed: nil, reason: reason, affectedSignals: signals, inputAges: inputs, fuelStatusBytes: mode, mapRPMSeparation: skew)
        }
        if let linkFailure { return rejected(linkFailure) }
        guard targetProfile else { return rejected(.profileUnconfirmed) }
        let unavailable = inputs.prefix(4).filter { !$0.fresh || ($0.signal != .fuelStatus && readings[$0.signal]?.value?.isFinite != true) }
        if !unavailable.isEmpty { return rejected(.inputsUnavailable, signals: unavailable.map(\.signal)) }
        guard let rpm, let rpmValue = rpm.value, rpmValue > 0 else { return rejected(.engineStopped, signals: [.rpm]) }
        guard mode == [2, 0] else { return rejected(.fuelMode, signals: [.fuelStatus]) }
        guard let map, let mapValue = map.value, mapValue > 0,
              let intake, let intakeValue = intake.value, intakeValue > -273.15 else {
            return rejected(.invalidValue, signals: [.map, .intake])
        }
        guard let skew, skew <= loadSkew else { return rejected(.loadSamplesSeparated, signals: [.rpm, .map]) }
        if let previousReadings {
            let loadChanged = changed(rpm, from: previousReadings[.rpm]) || changed(map, from: previousReadings[.map])
            if skew > transientSkew && loadChanged {
                return rejected(.fuelInputsTransition, signals: [.rpm, .map])
            }
        }
        let lambdaSample = readings[.commandedLambda]
        let shouldUseLambda = commandedLambdaAvailable ?? (
            lambdaSample?.quality == .received || previousReadings?[.commandedLambda]?.quality == .received)
        if shouldUseLambda {
            guard let lambda = lambdaSample, lambda.isFresh(at: now, within: 12),
                  let value = lambda.value, value.isFinite else {
                return rejected(.inputsUnavailable, signals: [.commandedLambda])
            }
            guard (0.97...1.03).contains(value) else {
                return rejected(.nonStoichiometric, signals: [.commandedLambda])
            }
        }
        let airKGPerSecond = mapValue * 1000 / (dryAirGasConstant * (intakeValue + 273.15))
            * displacementM3 * rpmValue * referenceVE / 120
        let base = airKGPerSecond * 3600 / (referenceAFR * fuelDensityKGPerLitre)
        let corrected = base * calibration
        guard calibration.isFinite, calibration > 0, corrected.isFinite, base > 0 else { return rejected(.invalidValue) }
        let required = limits.prefix(shouldUseLambda ? 5 : 4)
        let expires = required.compactMap { signal, age in readings[signal].map { $0.monotonic + age } }.min()
        let boundary = modeBoundary ?? previousReadings.flatMap { previous -> Double? in
            guard let old = previous[.fuelStatus], old.bytes != mode else { return nil }
            return readings[.fuelStatus]?.monotonic
        }
        if let boundary {
            let outdated = required.map(\.0).filter { (readings[$0]?.monotonic ?? -.infinity) < boundary }
            if !outdated.isEmpty { return rejected(.fuelInputsTransition, signals: outdated) }
        }
        let effectiveSampleTime = required.compactMap { readings[$0.0]?.monotonic }.max() ?? now
        let provenance = FuelRateProvenance(method: .speedDensity, version: modelVersion,
                                            sampledAt: effectiveSampleTime, useOfCommandedLambda: shouldUseLambda, modeBoundary: boundary)
        let speed = readings[.speed].flatMap { sample -> DriveReading? in
            let skew = max(abs(sample.monotonic - rpm.monotonic), abs(sample.monotonic - map.monotonic))
            let maximumSkew = changed(sample, from: previousReadings?[.speed]) ? transientSkew : loadSkew
            guard sample.isFresh(at: now, within: DriveSignal.speed.pollDeadline), skew <= maximumSkew,
                  boundary.map({ sample.monotonic >= $0 }) ?? true else { return nil }
            return sample
        }
        return .init(rate: FuelRate(litresPerHour: corrected, baseLitresPerHour: base, calibration: calibration,
                                     validUntil: expires, provenance: provenance),
                     coherentSpeed: speed, reason: nil, affectedSignals: speed == nil ? [.speed] : [], inputAges: inputs, fuelStatusBytes: mode, mapRPMSeparation: skew)
    }

    private static func changed(_ sample: DriveReading, from previous: DriveReading?) -> Bool {
        guard let previous, previous.quality == .received, let prior = previous.value, let value = sample.value,
              prior.isFinite, value.isFinite, sample.monotonic > previous.monotonic else { return false }
        return abs(value - prior) > loadTransitionFraction * max(abs(value), abs(prior))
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
    public enum Boundary: Equatable, Sendable {
        case restart, uncertain
    }

    private var evidence = EngineStartEvidence()
    private var previousRuntime: DriveReading?
    private var previousZero: Double?
    private var saturatedInCurrentRun = false
    private var pendingRestart = false
    public private(set) var estimate: Date?
    public private(set) var boundary: Boundary?

    public init() {}

    /// Across a gap the previous counter is usable only as a comparison,
    /// never as a dated estimate or a continuous observation.
    public mutating func interruptLink() {
        evidence = EngineStartEvidence()
        previousZero = nil
        pendingRestart = false
        estimate = nil
        boundary = nil
    }

    /// Returns true after another observation corroborates a low counter after a fall.
    public mutating func update(runtime: DriveReading?, rpm: DriveReading?, at now: Double) -> Bool {
        boundary = nil
        if rpm?.isFresh(at: now, within: 4) == true, rpm?.value == 0 {
            if let previousZero, now > previousZero, now - previousZero <= TripInterval.maximumGap {
                previousRuntime = nil
                saturatedInCurrentRun = false
            }
            previousZero = now
            pendingRestart = false
            evidence = EngineStartEvidence()
            estimate = nil
            return false
        }
        previousZero = nil
        guard let runtime else { return false }
        guard runtime.isFresh(at: now, within: 4), let value = runtime.value, (1..<65535).contains(value),
              let rpm, rpm.isFresh(at: now, within: 4), let speed = rpm.value, speed > 0,
              abs(runtime.monotonic - rpm.monotonic) <= 4 else {
            evidence = EngineStartEvidence()
            pendingRestart = false
            if runtime.quality == .received && runtime.value == 65535 {
                if !saturatedInCurrentRun { boundary = .uncertain }
                saturatedInCurrentRun = true
                previousRuntime = nil
                estimate = nil
            }
            return false
        }
        if let previous = previousRuntime, let oldValue = previous.value {
            let elapsed = runtime.monotonic - previous.monotonic
            guard elapsed > 0 else { return false }
            let wallTimeMatches = abs(runtime.timestamp.timeIntervalSince(previous.timestamp) - elapsed) <= 2
            if value < oldValue {
                boundary = .uncertain
                pendingRestart = elapsed <= 30 && value <= elapsed + 2 && wallTimeMatches
                evidence = EngineStartEvidence()
                estimate = nil
            } else if elapsed > 30 || !wallTimeMatches {
                pendingRestart = false
                evidence = EngineStartEvidence()
                estimate = nil
            }
        }
        previousRuntime = runtime
        if let result = evidence.observe(runtime, rpm: rpm) {
            if pendingRestart {
                pendingRestart = false
                saturatedInCurrentRun = false
                boundary = .restart
            }
            if !saturatedInCurrentRun { estimate = result }
        }
        return boundary == .restart
    }
}
