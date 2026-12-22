import Foundation

/// Only these fields may cross into the history, the shared widget file or ActivityKit.
public struct OutsideTemperature: Codable, Hashable, Sendable {
    public enum Source: String, Codable, Sendable { case obd, nearby, city }
    public let celsius: Double
    public let date: Date
    public let source: Source
    public let city: String?

    private let ownerCheck: Bool?
    public var checkedECU: Bool { source == .obd && ownerCheck == true }
    public var caption: String {
        switch source {
        case .obd: checkedECU ? "ЭБУ" : "ЭБУ · не проверено"
        case .city: city ?? "Город"
        case .nearby: "Погода рядом"
        }
    }

    public init(celsius: Double, date: Date, source: Source, city: String? = nil, checked: Bool = false) {
        ownerCheck = source == .obd && checked ? true : nil
        self.celsius = celsius
        self.date = date
        self.source = source
        self.city = source == .city ? city.map { String($0.prefix(64)) } : nil
    }

    public var degrees: String {
        guard celsius.isFinite, (-90...65).contains(celsius) else { return "—" }
        return String(Int(celsius.rounded())).replacingOccurrences(of: "-", with: "−") + " °C"
    }

    public var expires: Date { date + (source == .obd ? DriveSignal.ambient.displayLifetime : 1800) }

    public func fresh(at now: Date) -> Bool {
        guard celsius.isFinite, (-90...65).contains(celsius), date <= now, now < expires else { return false }
        switch source {
        case .city: return city?.isEmpty == false
        case .nearby: return true
        case .obd: return celsius >= -40 && celsius <= 60 && celsius.rounded() == celsius
        }
    }

    public var origin: String {
        switch source {
        case .obd: checkedECU ? "0146 · сверено владельцем" : "0146 · показание ЭБУ не проверено"
        case .nearby: "Примерное местоположение"
        case .city: city ?? "Город"
        }
    }
}

public enum OutsideMode: String, Codable, Sendable, CaseIterable {
    case automatic, obdOnly, nearbyFirst, cityFirst, off
    public var usesWeather: Bool { self != .off && self != .obdOnly }
    public var usesLocation: Bool { self == .automatic || self == .nearbyFirst }

    public func select(obd: OutsideTemperature?, weather: OutsideTemperature?, at now: Date) -> OutsideTemperature? {
        let sensor = obd.flatMap { $0.source == .obd && $0.fresh(at: now) ? $0 : nil }
        let model = weather.flatMap { $0.source != .obd && $0.fresh(at: now) ? $0 : nil }
        switch self {
        case .off: return nil
        case .automatic: return sensor ?? model
        case .obdOnly: return sensor
        case .nearbyFirst: return model?.source == .nearby ? model : sensor ?? model
        case .cityFirst: return model?.source == .city ? model : sensor
        }
    }
}

/// A plausible response is not proof of the sensor's physical accuracy.
/// The first pair must be independently compared with a reference by the owner.
public struct AmbientProbe: Sendable, Equatable {
    public private(set) var last: DriveReading?
    public private(set) var stable = false
    public init() {}

    public mutating func receive(_ reading: DriveReading, advertised: Bool) {
        guard advertised, reading.signal == .ambient else { self = Self(); return }
        guard last?.monotonic != reading.monotonic else { return }
        defer { last = reading }
        guard let old = last, let a = Self.valid(old), let b = Self.valid(reading),
              (15...DriveSignal.ambient.displayLifetime).contains(reading.monotonic - old.monotonic),
              abs(reading.timestamp.timeIntervalSince(old.timestamp) - (reading.monotonic - old.monotonic)) <= 2
        else { stable = false; return }
        stable = abs(a - b) <= 3
    }

    private static func valid(_ r: DriveReading) -> Double? {
        guard r.signal == .ambient, r.quality == .received, r.bytes.count == 1, let v = r.value,
              Double(r.bytes[0]) - 40 == v, v > -40, v <= 60 else { return nil }
        return v
    }

    public func candidate(at now: Date, tick: Double) -> OutsideTemperature? {
        guard let last, last.isFresh(at: tick, within: DriveSignal.ambient.displayLifetime),
              let v = Self.valid(last) else { return nil }
        let item = OutsideTemperature(celsius: v, date: last.timestamp, source: .obd)
        return item.fresh(at: now) ? item : nil
    }

    public func verified(confirmed: Bool, at now: Date, tick: Double) -> OutsideTemperature? {
        guard stable, confirmed, let item = candidate(at: now, tick: tick) else { return nil }
        return OutsideTemperature(celsius: item.celsius, date: item.date, source: .obd, checked: true)
    }

    /// The display accepts the first real reply. This does not bypass the stricter
    /// gates for comparison, diagnostics or confirmation with a reference.
    public func display(confirmed: Bool, at now: Date, tick: Double) -> OutsideTemperature? {
        if let checked = verified(confirmed: confirmed, at: now, tick: tick) { return checked }
        guard let last, last.isFresh(at: tick, within: DriveSignal.ambient.displayLifetime),
              last.bytes.count == 1, let v = last.value, v == Double(last.bytes[0]) - 40 else { return nil }
        let item = OutsideTemperature(celsius: v, date: last.timestamp, source: .obd)
        return item.fresh(at: now) ? item : nil
    }
}

public struct WeatherCity: Codable, Hashable, Sendable {
    public let name: String
    public let admin1: String?
    public let country: String?
    public let latitude: Double
    public let longitude: Double

    // Open-Meteo Geocoding / GeoNames 1498894. Public city centre, never a phone fix.
    public static let miass = Self(name: "Миасс", admin1: "Челябинская", country: "Россия",
                                   latitude: 55.04552, longitude: 60.10756)
    public var valid: Bool {
        !name.isEmpty && name.count <= 64 && (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }
}

public enum OutsideWeather {
    public static let period: TimeInterval = 900

    public static func forecastURL(latitude: Double, longitude: Double, nearby: Bool) -> URL? {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
        let format = nearby ? "%.1f" : "%.2f"
        let lat = String(format: format, locale: Locale(identifier: "en_US_POSIX"), latitude)
        let lon = String(format: format, locale: Locale(identifier: "en_US_POSIX"), longitude)
        return URL(string: "https://api.open-meteo.com/v1/forecast?latitude=\(lat)&longitude=\(lon)&current=temperature_2m&timeformat=unixtime&timezone=UTC")
    }

    public static func searchURL(_ query: String) -> URL? {
        let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (2...64).contains(name.count) else { return nil }
        var c = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")
        c?.queryItems = [URLQueryItem(name: "name", value: name), URLQueryItem(name: "count", value: "8"),
                         URLQueryItem(name: "language", value: "ru"), URLQueryItem(name: "format", value: "json")]
        return c?.url
    }

    public static func cities(_ data: Data) throws -> [WeatherCity] {
        struct Response: Decodable { let results: [WeatherCity]? }
        return try JSONDecoder().decode(Response.self, from: data).results?.filter(\.valid) ?? []
    }

    public static func parse(_ data: Data, city: WeatherCity?, now: Date) throws -> OutsideTemperature {
        struct Response: Decodable {
            struct Current: Decodable { let time: Double; let temperature_2m: Double }
            let current: Current
            let current_units: [String: String]
            let utc_offset_seconds: Int
        }
        let response = try JSONDecoder().decode(Response.self, from: data)
        let value = OutsideTemperature(celsius: response.current.temperature_2m,
            date: Date(timeIntervalSince1970: response.current.time),
            source: city == nil ? .nearby : .city, city: city?.name)
        guard response.current_units["temperature_2m"] == "°C", response.current_units["time"] == "unixtime",
              response.utc_offset_seconds == 0, value.fresh(at: now) else { throw URLError(.cannotParseResponse) }
        return value
    }
}

/// Advances only on completed wire attempts. Re-reading a published value,
/// repainting the view and waiting for the bus cannot extend the observed span.
public struct AmbientResponses: Sendable {
    public private(set) var successes = 0
    public private(set) var failures = 0
    public private(set) var minimum: Int?
    public private(set) var maximum: Int?
    public private(set) var lastSuccess: DriveReading?
    public private(set) var lastFailed = false
    public private(set) var unchangedSeconds: TimeInterval = 0
    private var lastAttempt: Double?
    private var since: Double?
    public init() {}

    public mutating func record(_ sample: DriveReading) {
        guard sample.signal == .ambient, sample.monotonic.isFinite,
              sample.monotonic > (lastAttempt ?? -.infinity) else { return }
        lastAttempt = sample.monotonic
        guard sample.quality == .received, sample.bytes.count == 1,
              sample.value == Double(sample.bytes[0]) - 40 else {
            failures += 1
            lastFailed = true
            since = nil
            unchangedSeconds = 0
            return
        }
        let v = Int(sample.bytes[0]) - 40
        if let old = lastSuccess, old.bytes == sample.bytes, let since,
           sample.monotonic - old.monotonic < DriveSignal.ambient.displayLifetime {
            unchangedSeconds = sample.monotonic - since
        } else {
            since = sample.monotonic
            unchangedSeconds = 0
        }
        lastFailed = false
        lastSuccess = sample
        successes += 1
        minimum = min(minimum ?? v, v)
        maximum = max(maximum ?? v, v)
    }
}
