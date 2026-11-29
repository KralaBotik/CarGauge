import Foundation

public struct TripFrame: Sendable {
    public let timestamp: Date
    public let monotonic: Double
    public let readings: [DriveReading]
    public let rpm: Double?
    public let speed: Double?
    public let fuel: FuelRate?
    public let fuelSpeedCoherent: Bool
    public let allowsPriorFuelWindow: Bool
    public let estimatedEngineStart: Date?
    public let connectedAt: Date?

    public init(timestamp: Date, monotonic: Double, readings: [DriveReading], rpm: Double?, speed: Double?,
                fuel: FuelRate?, estimatedEngineStart: Date? = nil, connectedAt: Date? = nil, fuelSpeedCoherent: Bool = true,
                allowsPriorFuelWindow: Bool = false) {
        self.timestamp = timestamp
        self.monotonic = monotonic
        self.readings = readings
        self.rpm = rpm
        self.speed = speed
        self.fuel = fuel
        self.fuelSpeedCoherent = fuelSpeedCoherent
        self.allowsPriorFuelWindow = allowsPriorFuelWindow
        self.estimatedEngineStart = estimatedEngineStart
        self.connectedAt = connectedAt
    }
}

public struct TripInterval: Equatable, Sendable {
    public static let maximumGap: Double = 6
    public var observedSeconds: Double = 0
    public var distanceKm: Double?
    public var baseLitres: Double?
    public var litres: Double?
    public var pairedKm: Double?
    public var pairedLitres: Double?
    public var fuelCoveredSeconds: Double = 0
    public var pairedCoveredSeconds: Double = 0
    public var idleSeconds: Double = 0
    public var idleLitres: Double?

    public static func between(_ a: TripFrame, _ b: TripFrame) -> Self? {
        let elapsed = b.monotonic - a.monotonic
        guard elapsed > 0, elapsed <= maximumGap else { return nil }
        var interval = Self()
        // An observed stop or absent RPM ends the common engine-running coverage.
        guard let rpmA = a.rpm, let rpmB = b.rpm, rpmA > 0, rpmB > 0 else { return interval }
        interval.observedSeconds = elapsed
        if let x = a.speed, let y = b.speed, x >= 0, y >= 0, x.isFinite, y.isFinite {
            interval.distanceKm = (x + y) * elapsed / 7200
            if x == 0, y == 0 { interval.idleSeconds = elapsed }
        }
        if let x = a.fuel, let y = b.fuel, x.calibration == y.calibration, x.modelKey == y.modelKey {
            var parts: [ClosedRange<Double>] = []
            if let sampledA = x.provenance, let sampledB = y.provenance,
               sampledA.useOfCommandedLambda == sampledB.useOfCommandedLambda,
               sampledA.modeBoundary == sampledB.modeBoundary {
                parts = coveredParts(a.monotonic...b.monotonic, first: x, second: y,
                                     sampleA: sampledA.sampledAt, sampleB: sampledB.sampledAt)
                for part in parts {
                    let seconds = part.upperBound - part.lowerBound
                    interval.fuelCoveredSeconds += seconds
                    let hasGapBeforeNextSample = (x.validUntil ?? sampledA.sampledAt) < sampledB.sampledAt
                    let base = hasGapBeforeNextSample && part.upperBound <= sampledB.sampledAt
                        ? seconds * x.baseLitresPerHour / 3600
                        : integral(part, at: sampledA.sampledAt, value: x.baseLitresPerHour,
                                   to: sampledB.sampledAt, value: y.baseLitresPerHour)
                    interval.baseLitres = (interval.baseLitres ?? 0) + base
                    interval.litres = (interval.litres ?? 0) + base * x.calibration
                }
            } else if x.provenance == nil, y.provenance == nil, x.validUntil.map({ $0 >= b.monotonic }) ?? true {
                // Historical frame producers did not record their sample time.
                parts = [a.monotonic...b.monotonic]
                interval.fuelCoveredSeconds = elapsed
                interval.baseLitres = (x.baseLitresPerHour + y.baseLitresPerHour) * elapsed / 7200
                interval.litres = (x.litresPerHour + y.litresPerHour) * elapsed / 7200
            }
            if let fuel = interval.litres, a.fuelSpeedCoherent, b.fuelSpeedCoherent,
               let speedA = a.speed, let speedB = b.speed, interval.distanceKm != nil {
                interval.pairedCoveredSeconds = interval.fuelCoveredSeconds
                interval.pairedKm = parts.reduce(0) { sum, part in
                    sum + integral(part, at: a.monotonic, value: speedA, to: b.monotonic, value: speedB)
                }
                interval.pairedLitres = fuel
                if interval.idleSeconds > 0 { interval.idleLitres = fuel }
            }
        } else if b.fuel == nil, b.allowsPriorFuelWindow,
                  let prior = a.fuel, let observation = prior.provenance, let expiry = prior.validUntil,
                  observation.sampledAt <= a.monotonic, expiry.isFinite, expiry > a.monotonic {
            let seconds = min(b.monotonic, expiry) - a.monotonic
            interval.fuelCoveredSeconds = seconds
            interval.baseLitres = prior.baseLitresPerHour * seconds / 3600
            interval.litres = prior.litresPerHour * seconds / 3600
        }
        return interval
    }

    /// A current sample can arrive before the previous estimate expires, even
    /// if publication occurs later. Otherwise retain only the supported ends.
    private static func coveredParts(_ interval: ClosedRange<Double>, first: FuelRate, second: FuelRate,
                                     sampleA: Double, sampleB: Double) -> [ClosedRange<Double>] {
        guard let expiryA = first.validUntil, let expiryB = second.validUntil,
              sampleA.isFinite, sampleB.isFinite, expiryA.isFinite, expiryB.isFinite,
              sampleA <= interval.lowerBound, sampleA <= sampleB, sampleB <= interval.upperBound,
              sampleA <= expiryA, sampleB <= expiryB else { return [] }
        func clip(_ start: Double, _ end: Double) -> ClosedRange<Double>? {
            let lower = max(interval.lowerBound, start)
            let upper = min(interval.upperBound, end)
            return lower < upper ? lower...upper : nil
        }
        if sampleB <= expiryA {
            return [clip(sampleA, expiryB)].compactMap { $0 }
        }
        return [clip(sampleA, expiryA), clip(sampleB, expiryB)].compactMap { $0 }
    }

    private static func integral(_ part: ClosedRange<Double>, at t0: Double, value v0: Double,
                                 to t1: Double, value v1: Double) -> Double {
        guard t1 > t0 else { return v1 * (part.upperBound - part.lowerBound) / 3600 }
        func value(at time: Double) -> Double {
            let alpha = (time - t0) / (t1 - t0)
            return v0 + (v1 - v0) * alpha
        }
        let from = max(part.lowerBound, t0)
        let through = min(part.upperBound, t1)
        let interpolated = from < through ? (value(at: from) + value(at: through)) * (through - from) / 7200 : 0
        let heldFirst = max(0, min(part.upperBound, t0) - part.lowerBound) * v0 / 3600
        let heldLast = max(0, part.upperBound - max(part.lowerBound, t1)) * v1 / 3600
        return heldFirst + interpolated + heldLast
    }
}

public struct RecordedTrip: Codable, Identifiable, Sendable {
    public let id: Int64
    public let startedAt: Date
    public let lastObservation: Date
    public let finishReason: String?
    public let elapsedSeconds: Double
    public let estimatedEngineStart: Date?
    public let connectedAt: Date?
    public let observedEngineSeconds: Double
    public let distanceKm: Double?
    public let distanceSeconds: Double
    public let litres: Double?
    public let fuelSeconds: Double
    public let averageLitresPer100km: Double?
    public let idleSeconds: Double
    public let idleLitres: Double?
    public let peakSpeed: Double?
    public let pairedFuelSeconds: Double?
    public let fuelMethod: String?
    public var confirmedStoppedSeconds: Double? = nil

    public var fuelCoverage: Double? {
        elapsedSeconds > 0 ? min(1, fuelSeconds / elapsedSeconds) : nil
    }

    public var observedFuelCoverage: Double? {
        observedEngineSeconds > 0 ? min(1, fuelSeconds / observedEngineSeconds) : nil
    }

    public var unknownEngineSeconds: Double {
        max(0, elapsedSeconds - observedEngineSeconds - (confirmedStoppedSeconds ?? 0))
    }

    public var unknownFuelSeconds: Double {
        max(0, elapsedSeconds - fuelSeconds - (confirmedStoppedSeconds ?? 0))
    }

    public var pairedFuelCoverage: Double? {
        guard observedEngineSeconds > 0, let pairedFuelSeconds else { return nil }
        return min(1, pairedFuelSeconds / observedEngineSeconds)
    }
}

public struct TripPlot: Sendable {
    public struct Point: Identifiable, Sendable {
        public let id: Int64
        public let time: Double
        public let value: Double
        public let segment: Int
    }
    public let seconds: Double
    public let series: [DriveSignal: [Point]]
    public let fuel: [Point]
    public let gaps: Int
}

public struct FuelCalibrationState: Sendable {
    public let factor: Double
    public let initialOdometer: Double?
    public let initialDate: Date?
    public let matchedFills: Int
    public let historicUnvalidatedFactor: Double?
    public let historicUnvalidatedFills: Int
}

public enum FuelCalibrationError: LocalizedError {
    case invalid, coverage, alreadyStarted, noStart, activeEngine, unobserved, alreadyCalibrated, previousEpoch
    case unobservedStop
    public var errorDescription: String? {
        switch self {
        case .invalid: "Проверьте литры и показания одометра полной заправки."
        case .coverage: "Мало данных между заправками. Нужен непрерывный расчёт расхода за весь период работы двигателя и сопоставимый пробег."
        case .alreadyStarted: "Начальная заправка уже записана."
        case .noStart: "Сначала отметьте полную заправку."
        case .activeEngine: "Завершите текущую запись с остановленным двигателем."
        case .unobserved: "В интервале есть поездки с неизвестной границей работы двигателя."
        case .unobservedStop: "Неизвестен расход между последним замером работающего двигателя и первым нулевым RPM. Интервал исключён из калибровки."
        case .previousEpoch: "Этот интервал закончился до сброса. Для него нужно отдельное подтверждение."
        case .alreadyCalibrated: "Этот период пересекается с уже учтённой заправкой."
        }
    }
}
