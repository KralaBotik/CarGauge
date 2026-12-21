import Foundation

public enum CarPlayFuelUnit: String, Codable, Hashable, Sendable {
    case litresPerHour, litresPer100km

    public var title: String { self == .litresPerHour ? "л/ч" : "л/100 км" }
}

public struct CarPlayFuelReading: Codable, Hashable, Sendable {
    public let value: Double
    public let unit: CarPlayFuelUnit
    public let observedAt: Date
    public let expiresAt: Date

    public init(value: Double, unit: CarPlayFuelUnit, observedAt: Date, expiresAt: Date) {
        self.value = value
        self.unit = unit
        self.observedAt = observedAt
        self.expiresAt = expiresAt
    }

    /// Converts the existing calibrated estimator output. A missing speed
    /// does not establish that the vehicle is stationary.
    public static func display(rate: FuelRate?, speed: DriveReading?, at now: Date,
                               monotonic: Double) -> Self? {
        guard let rate, let rateExpiry = rate.validUntil, rateExpiry > monotonic,
              let speed, speed.isFresh(at: monotonic, within: 3),
              let kmh = speed.value, kmh.isFinite, kmh >= 0 else { return nil }
        let value = kmh == 0 ? rate.litresPerHour : rate.litresPer100km(speed: kmh)
        guard let value, value.isFinite, value >= 0 else { return nil }
        // The estimate and speed must both be eligible at observation time.
        // Screen retention covers a single expected CarPlay refresh period.
        let expiresAt = now + CarPlayActivityState.fuelLifetime
        return Self(value: value, unit: kmh == 0 ? .litresPerHour : .litresPer100km,
                    observedAt: now, expiresAt: expiresAt)
    }

    func isCurrent(at date: Date) -> Bool {
        value.isFinite && value >= 0 && date >= observedAt && date < expiresAt
    }
}

public struct CarPlayChartPoint: Codable, Hashable, Sendable {
    public let ageSeconds: Int
    public let value: Double
    public let startsSegment: Bool

    public init(ageSeconds: Int, value: Double, startsSegment: Bool) {
        self.ageSeconds = ageSeconds
        self.value = value
        self.startsSegment = startsSegment
    }
}

public struct CarPlayActivityDiagnostics: Codable, Hashable, Sendable {
    public let publication: UInt64
    public let ble: String
    public let obd: String

    public init(publication: UInt64, ble: String, obd: String) {
        self.publication = publication
        self.ble = String(ble.prefix(24))
        self.obd = String(obd.prefix(24))
    }
}

/// Encoded as the ActivityKit ContentState without importing its framework.
public struct CarPlayActivityState: Codable, Hashable, Sendable {
    public static let coolantLifetime: TimeInterval = 20
    public static let fuelLifetime: TimeInterval = 12
    public static let temperatureWindow: TimeInterval = 300
    public static let fuelWindow: TimeInterval = 60
    public static let maxTemperaturePoints = 22
    public static let maxFuelPoints = 14

    public let coolant: Int?
    public let sampleDate: Date?
    public let level: ThermalLevel
    public let fuel: CarPlayFuelReading?
    public let temperaturePoints: [CarPlayChartPoint]
    public let fuelPoints: [CarPlayChartPoint]
    public let outside: OutsideTemperature?
    public let badge: CoolantBadge?
    public let diagnostics: CarPlayActivityDiagnostics?

    public init(coolant: Int?, sampleDate: Date?, level: ThermalLevel, fuel: CarPlayFuelReading? = nil,
                temperaturePoints: [CarPlayChartPoint] = [], fuelPoints: [CarPlayChartPoint] = [],
                diagnostics: CarPlayActivityDiagnostics? = nil, badge: CoolantBadge? = nil, outside: OutsideTemperature? = nil) {
        self.outside = coolant == nil ? nil : outside
        self.badge = CoolantBadge.resolve(badge, temperature: coolant, alert: level)
        self.coolant = coolant
        self.sampleDate = sampleDate
        self.level = level
        self.fuel = fuel
        self.temperaturePoints = Array(temperaturePoints.suffix(Self.maxTemperaturePoints))
        self.fuelPoints = Array(fuelPoints.suffix(Self.maxFuelPoints))
        self.diagnostics = diagnostics
    }

    // ActivityKit can retain the previous app version's three-field payload.
    private enum CodingKeys: String, CodingKey {
        case coolant, sampleDate, level, fuel, temperaturePoints, fuelPoints, diagnostics, badge, outside
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(coolant: values.decodeIfPresent(Int.self, forKey: .coolant),
            sampleDate: values.decodeIfPresent(Date.self, forKey: .sampleDate),
            level: values.decode(ThermalLevel.self, forKey: .level),
            fuel: values.decodeIfPresent(CarPlayFuelReading.self, forKey: .fuel),
            temperaturePoints: values.decodeIfPresent([CarPlayChartPoint].self, forKey: .temperaturePoints) ?? [],
            fuelPoints: values.decodeIfPresent([CarPlayChartPoint].self, forKey: .fuelPoints) ?? [],
            diagnostics: values.decodeIfPresent(CarPlayActivityDiagnostics.self, forKey: .diagnostics),
            badge: values.decodeIfPresent(CoolantBadge.self, forKey: .badge),
            outside: values.decodeIfPresent(OutsideTemperature.self, forKey: .outside))
    }

    public var coolantExpiresAt: Date? { sampleDate.map { $0 + Self.coolantLifetime } }

    public func temperature(at date: Date, systemIsStale: Bool) -> Int? {
        guard !systemIsStale, let sampleDate, date >= sampleDate,
              date.timeIntervalSince(sampleDate) < Self.coolantLifetime else { return nil }
        return coolant
    }

    public func visibleOutside(at date: Date, systemIsStale: Bool) -> OutsideTemperature? {
        guard temperature(at: date, systemIsStale: systemIsStale) != nil,
              let outside, outside.fresh(at: date) else { return nil }
        return outside
    }

    public func visibleBadge(at date: Date, systemIsStale: Bool) -> CoolantBadge? {
        temperature(at: date, systemIsStale: systemIsStale) == nil ? nil : badge
    }

    public func currentFuel(at date: Date, systemIsStale _: Bool) -> CarPlayFuelReading? {
        guard let fuel, fuel.isCurrent(at: date) else { return nil }
        return fuel
    }
}

/// Bounded in-memory observations with explicit segment boundaries.
public struct CarPlayActivityBuffer: Sendable {
    private struct Sample: Sendable {
        let at: Date
        let value: Double
        let segment: UInt64
    }

    private var temperatureSeries: [Sample] = []
    private var rateSeries: [Sample] = []
    private var temperatureSegment: UInt64 = 0
    private var fuelSegment: UInt64 = 0
    private var latestTemperature: Reading?
    private var lastTemperatureDate: Date?
    private var latestFuel: CarPlayFuelReading?
    private var lastUnit: CarPlayFuelUnit?
    private var level: ThermalLevel = .normal

    public init() {}

    public mutating func recordTemperature(_ reading: Reading, level: ThermalLevel) {
        guard reading.value.isFinite, (-40...215).contains(reading.value) else { return }
        if let prior = lastTemperatureDate {
            if reading.timestamp == prior {
                // Starting a card can re-evaluate the same fresh measurement
                // after the owner changed a warning threshold. Never revive a gap.
                if latestTemperature?.value == reading.value { self.level = level }
                return
            }
            if reading.timestamp < prior {
                temperatureSeries.removeAll()
                rateSeries.removeAll()
                latestFuel = nil
            } else if reading.timestamp.timeIntervalSince(prior) > 8 {
                temperatureSegment &+= 1
            }
        }
        let sample = Sample(at: reading.timestamp, value: reading.value, segment: temperatureSegment)
        let oldest = reading.timestamp - CarPlayActivityState.temperatureWindow
        temperatureSeries.removeAll { $0.at < oldest }
        temperatureSeries.append(sample)
        if temperatureSeries.count > 360 { temperatureSeries.removeFirst() }
        self.level = level
        latestTemperature = reading
        lastTemperatureDate = reading.timestamp
    }

    public mutating func recordFuel(_ reading: CarPlayFuelReading?) {
        guard let reading, reading.isCurrent(at: reading.observedAt) else {
            if latestFuel != nil { fuelSegment &+= 1 }
            latestFuel = nil
            return
        }
        if let prior = rateSeries.last {
            if reading.unit != lastUnit || reading.observedAt < prior.at { rateSeries.removeAll() }
            else if reading.observedAt == prior.at { return }
            else if reading.observedAt.timeIntervalSince(prior.at) > 8 { fuelSegment &+= 1 }
        }
        let oldest = reading.observedAt - CarPlayActivityState.fuelWindow
        rateSeries.removeAll { $0.at < oldest }
        rateSeries.append(Sample(at: reading.observedAt, value: reading.value, segment: fuelSegment))
        if rateSeries.count > 90 { rateSeries.removeFirst() }
        latestFuel = reading
        lastUnit = reading.unit
    }

    public mutating func invalidateTemperature() {
        if latestTemperature != nil { temperatureSegment &+= 1 }
        latestTemperature = nil
    }

    public mutating func interrupt() {
        invalidateTemperature()
        recordFuel(nil)
    }

    public func state(at now: Date, diagnostics: CarPlayActivityDiagnostics? = nil, temperatureOnly: Bool = false,
                      badge: CoolantBadge? = nil, outside: OutsideTemperature? = nil) -> CarPlayActivityState {
        let currentTemperature = latestTemperature.flatMap { sample in
            sample.isFresh(at: now, maxAge: CarPlayActivityState.coolantLifetime) ? sample : nil
        }
        if temperatureOnly {
            return CarPlayActivityState(coolant: currentTemperature.map { Int($0.value.rounded()) },
                sampleDate: lastTemperatureDate, level: currentTemperature == nil ? .normal : level,
                diagnostics: diagnostics, badge: badge, outside: outside?.fresh(at: now) == true ? outside : nil)
        }
        let currentFuel = latestFuel.flatMap { $0.isCurrent(at: now) ? $0 : nil }
        return CarPlayActivityState(coolant: currentTemperature.map { Int($0.value.rounded()) },
            sampleDate: lastTemperatureDate, level: currentTemperature == nil ? .normal : level,
            fuel: currentFuel,
            temperaturePoints: currentTemperature == nil ? [] : chart(temperatureSeries, now: now,
                window: CarPlayActivityState.temperatureWindow, limit: CarPlayActivityState.maxTemperaturePoints),
            fuelPoints: currentFuel == nil ? [] : chart(rateSeries, now: now,
                window: CarPlayActivityState.fuelWindow, limit: CarPlayActivityState.maxFuelPoints),
            diagnostics: diagnostics, badge: badge, outside: outside?.fresh(at: now) == true ? outside : nil)
    }

    private func chart(_ series: [Sample], now: Date, window: TimeInterval, limit: Int) -> [CarPlayChartPoint] {
        let recent = series.filter { $0.at <= now && $0.at >= now - window }
        var selected: [Sample] = []
        if recent.count <= limit {
            selected = recent
        } else {
            // Fixed time buckets preserve both extrema and the latest actual
            // observation. Segment IDs survive reduction, even if a gap is brief.
            let count = (limit - 2) / 2
            let groups = Dictionary(grouping: recent.dropFirst().dropLast()) { sample in
                min(count - 1, Int(sample.at.timeIntervalSince(now - window) * Double(count) / window))
            }
            selected = [recent[0]]
            for bucket in groups.keys.sorted() {
                guard let group = groups[bucket], let low = group.min(by: { $0.value < $1.value }),
                      let high = group.max(by: { $0.value < $1.value }) else { continue }
                if low.at == high.at { selected.append(low) }
                else { selected += [low, high].sorted { $0.at < $1.at } }
            }
            selected.append(recent[recent.count - 1])
        }
        var segment: UInt64?
        return selected.map {
            let change = segment != $0.segment
            segment = $0.segment
            return CarPlayChartPoint(ageSeconds: Int(now.timeIntervalSince($0.at).rounded()), value: $0.value,
                                     startsSegment: change)
        }
    }
}

public struct CarPlayPublicationClock: Sendable {
    public static let minimumSpacing: Double = 8
    private var last: Double?
    private var thermal: ThermalLevel?

    public init() {}

    public func shouldPublish(at time: Double, level: ThermalLevel) -> Bool {
        (last.map { time - $0 >= Self.minimumSpacing } ?? true) || thermal != level
    }

    public mutating func published(at time: Double, level: ThermalLevel) {
        last = time
        thermal = level
    }

    public mutating func resetSpacing() {
        last = nil
        thermal = nil
    }
}

/// The request and update paths share one sequence for the process lifetime.
public struct CarPlayPublicationSequence: Sendable {
    public private(set) var current: UInt64 = 0

    public init() {}

    public var next: UInt64 { current + 1 }

    public mutating func commit(_ value: UInt64) {
        if value == next { current = value }
    }
}

/// Reserve a request while the previous handle is finishing asynchronously.
public struct CarPlayActivityStartGate: Sendable {
    private var reserved = false

    public init() {}

    public mutating func reserve(hasActiveHandle: Bool) -> Bool {
        guard !hasActiveHandle, !reserved else { return false }
        reserved = true
        return true
    }

    public mutating func release() { reserved = false }
}
