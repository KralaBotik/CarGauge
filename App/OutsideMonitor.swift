import CarGaugeCore
import Combine
import Foundation
#if canImport(CoreLocation)
import CoreLocation
#endif

/// Runs alongside the display. No location or HTTP operation is awaited by the ELM loop.
@MainActor final class OutsideMonitor: NSObject, ObservableObject {
    private enum Key {
        static let compare = "outside.compareCity.v1"
        static let mode = "outside.mode.v1"
        static let location = "outside.allowApproximate.v1"
        static let city = "outside.city.v1"
        static let verified = "outside.verifiedAdapter.v1"
    }
    private let defaults: UserDefaults
    @Published private(set) var mode: OutsideMode
    @Published private(set) var locationEnabled: Bool
    @Published private(set) var city: WeatherCity
    @Published private(set) var probe = AmbientProbe()
    @Published private(set) var advertised: Bool?
    @Published private(set) var confirmed = false
    @Published private(set) var weather: OutsideTemperature?
    @Published private(set) var notice: String?
    @Published private(set) var responses = AmbientResponses()
    @Published private(set) var intake: DriveReading?
    @Published private(set) var compareCity: Bool
    var collectWeather: Bool { mode.usesWeather || (mode == .obdOnly && compareCity) }
    private var adapter: UUID?
    private var active = false
    private var nextRequest: Date = .distantPast
    private var nextFix: Date = .distantPast
    private var task: Task<Void, Never>?
    private var version = UUID()
    var preferencesChanged: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        compareCity = defaults.bool(forKey: Key.compare)
        mode = defaults.string(forKey: Key.mode).flatMap(OutsideMode.init(rawValue:)) ?? .automatic
        locationEnabled = defaults.bool(forKey: Key.location)
        city = defaults.data(forKey: Key.city)
            .flatMap { try? JSONDecoder().decode(WeatherCity.self, from: $0) }
            .flatMap { $0.valid ? $0 : nil } ?? .miass
        super.init()
    }

    func connect(_ id: UUID?) {
        disconnect()
        resetTrip()
        adapter = id
        confirmed = id != nil && defaults.string(forKey: Key.verified) == id?.uuidString
    }

    func resetTrip() {
        responses = AmbientResponses()
        probe = AmbientProbe()
        intake = nil
    }

    func setCompareCity(_ enabled: Bool) {
        compareCity = enabled
        defaults.set(enabled, forKey: Key.compare)
        changed()
    }

    func disconnect() {
        intake = nil
        if task != nil, weather == nil { nextRequest = .distantPast }
        cancelPending()
        adapter = nil
        confirmed = false
        advertised = nil
        probe = AmbientProbe()
        // A new connection may be in a different town. Never reuse the previous phone fix.
        if weather?.source == .nearby { weather = nil; nextRequest = .distantPast }
    }

    func scene(active: Bool) {
        self.active = active
        #if canImport(CoreLocation)
        if !active, locating { stopLocation(); nextFix = Date() + 180 }
        if active, locationEnabled, mode.usesLocation, authorized, weather?.source != .nearby,
           Date() >= nextFix {
            nextRequest = .distantPast
        }
        #endif
    }

    func observe(_ sample: DriveReading?, support: Bool?, now: Date, tick: Double,
                 inlet: DriveReading? = nil) -> OutsideTemperature? {
        guard mode != .off, adapter != nil else { return nil }
        if advertised != support { advertised = support }
        if let inlet, inlet.signal == .intake { intake = inlet }
        if let sample, support == true {
            responses.record(sample)
            probe.receive(sample, advertised: true)
        } else if support != true, probe.last != nil {
            probe = AmbientProbe()
        }
        let sensor = probe.display(confirmed: confirmed, at: now, tick: tick)
        if collectWeather { refreshIfNeeded(now) }
        return mode.select(obd: sensor, weather: weather, at: now)
    }

    func current(at now: Date) -> OutsideTemperature? {
        #if DEBUG
        if let preview, mode.usesWeather {
            return OutsideTemperature(celsius: preview.celsius, date: now - 600, source: .city, city: city.name)
        }
        #endif
        guard adapter != nil else { return nil }
        return mode.select(obd: probe.display(confirmed: confirmed, at: now, tick: DriveClock.now),
                           weather: weather, at: now)
    }
    #if DEBUG
    var preview: OutsideTemperature? {
        didSet { weather = preview }
    }

    func previewECU(at now: Date) throws {
        let tick = DriveClock.now
        adapter = UUID()
        advertised = true
        for offset in stride(from: -182.0, through: -2.0, by: 30.0) {
            let r = try DriveReading.decode(.ambient, response: "41 46 16",
                                                      timestamp: now + offset, monotonic: tick + offset)
            responses.record(r)
            probe.receive(r, advertised: true)
        }
        intake = DriveReading(signal: .intake, value: 3, bytes: [43], timestamp: now - 2, monotonic: tick - 2)
        weather = OutsideTemperature(celsius: -21, date: now - 600, source: .city, city: city.name)
    }
    #endif

    func setMode(_ value: OutsideMode) {
        mode = value
        defaults.set(value.rawValue, forKey: Key.mode)
        if !value.usesLocation { locationEnabled = false; defaults.set(false, forKey: Key.location) }
        if value == .off { resetTrip(); advertised = nil }
        changed()
    }

    func setCity(_ value: WeatherCity) {
        guard value.valid else { return }
        city = value
        defaults.set(try? JSONEncoder().encode(value), forKey: Key.city)
        changed()
    }

    func setLocation(_ enabled: Bool) {
        locationEnabled = enabled && mode.usesLocation
        defaults.set(locationEnabled, forKey: Key.location)
        changed()
        #if canImport(CoreLocation)
        if locationEnabled, active, location.authorizationStatus == .notDetermined {
            location.requestWhenInUseAuthorization()
        }
        #endif
    }

    func confirm(_ value: Bool) {
        if value {
            guard let adapter, probe.stable, probe.candidate(at: .now, tick: DriveClock.now) != nil else { return }
            defaults.set(adapter.uuidString, forKey: Key.verified)
        } else {
            defaults.removeObject(forKey: Key.verified)
        }
        confirmed = value
        preferencesChanged?()
    }

    private func changed() {
        cancelPending()
        weather = nil
        notice = nil
        nextRequest = .distantPast
        nextFix = .distantPast
        preferencesChanged?()
    }

    private func cancelPending() {
        version = UUID()
        task?.cancel()
        task = nil
        #if canImport(CoreLocation)
        stopLocation()
        #endif
    }

    private func refreshIfNeeded(_ now: Date) {
        #if canImport(CoreLocation)
        guard task == nil, !locating, now >= nextRequest || nextRequest.timeIntervalSince(now) > OutsideWeather.period + 5 else { return }
        if mode.usesLocation && locationEnabled && active && authorized && now >= nextFix {
            nextFix = now + OutsideWeather.period
            locating = true
            location.requestLocation()
            timeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                self?.fallback()
            }
        } else {
            fetch(city: city)
        }
        #endif
    }

    #if canImport(CoreLocation)
    private lazy var location: CLLocationManager = {
        let manager = CLLocationManager()
        manager.desiredAccuracy = kCLLocationAccuracyReduced
        manager.delegate = self
        return manager
    }()
    private var locating = false
    private var timeout: Task<Void, Never>?
    private var authorized: Bool {
        location.authorizationStatus == .authorizedWhenInUse || location.authorizationStatus == .authorizedAlways
    }
    var locationDenied: Bool {
        locationEnabled && (location.authorizationStatus == .denied || location.authorizationStatus == .restricted)
    }

    private func stopLocation() {
        guard locating else { return }
        locating = false
        timeout?.cancel()
        timeout = nil
        location.stopUpdatingLocation()
    }

    private func fallback() {
        guard locating else { return }
        nextFix = Date() + 180
        stopLocation()
        fetch(city: city)
    }

    private func fetch(city target: WeatherCity?, coordinate: CLLocationCoordinate2D? = nil) {
        guard adapter != nil, collectWeather,
              let lat = target?.latitude ?? coordinate?.latitude, let lon = target?.longitude ?? coordinate?.longitude,
              let url = OutsideWeather.forecastURL(latitude: lat, longitude: lon, nearby: target == nil) else { return }
        let token = version
        nextRequest = Date() + OutsideWeather.period
        task = Task { [weak self] in
            do {
                let payload = try await OpenMeteoClient.get(url)
                let value = try OutsideWeather.parse(payload, city: target, now: .now)
                guard let self, token == version, !Task.isCancelled else { return }
                weather = value
                notice = nil
                task = nil
            } catch {
                guard let self, token == version, !Task.isCancelled else { return }
                task = nil
                nextRequest = Date() + 180
                notice = "Не удалось обновить погоду. Повторим позже."
                if target == nil, weather?.fresh(at: .now) != true { fetch(city: city) }
            }
        }
    }
    #endif
}

#if canImport(CoreLocation)
extension OutsideMonitor: @preconcurrency CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard locationEnabled, mode.usesLocation else { return }
        if !authorized {
            cancelPending()
            if weather?.source == .nearby { weather = nil }
            preferencesChanged?()
        }
        nextRequest = .distantPast
        notice = nil
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) { fallback() }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard locating, active, locationEnabled, authorized else { return }
        guard let fix = locations.last, (0...25_000).contains(fix.horizontalAccuracy),
              (-300...5).contains(fix.timestamp.timeIntervalSinceNow),
              CLLocationCoordinate2DIsValid(fix.coordinate) else { fallback(); return }
        stopLocation()
        fetch(city: nil, coordinate: fix.coordinate)
    }
}

enum OpenMeteoClient {
    static func get(_ url: URL) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 131072 else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}
#endif
