import Foundation
import Testing
@testable import CarGaugeCore

private let epoch = Date(timeIntervalSince1970: 1797883200)

@Test @MainActor func advertisedAmbientIsNotByItselfAValidatedMeasurement() throws {
    let mask: UInt32 = 0xBC000000
    #expect(mask & (1 << 26) != 0)
    #expect(VehiclePollPlan.advertised(base: 0x40, mask: mask) == [0x41,0x43,0x44,0x45,0x46])
    #expect(ELM327Client.allowedCommands.contains("0146"))
    func reading(_ seconds: Double, _ response: String = "414610") throws -> DriveReading {
        try .decode(.ambient, response: response, timestamp: epoch + seconds, monotonic: seconds)
    }
    var probe = AmbientProbe()
    #expect(probe.verified(confirmed: true, at: epoch, tick: 0) == nil)
    let first = try reading(0)
    probe.receive(first, advertised: true)
    probe.receive(first, advertised: true)
    #expect(probe.candidate(at: epoch, tick: 0)?.celsius == -24)
    #expect(probe.verified(confirmed: true, at: epoch, tick: 0) == nil)
    probe.receive(try reading(30, "41 46 11"), advertised: true)
    #expect(probe.verified(confirmed: false, at: epoch + 30, tick: 30) == nil)
    #expect(probe.verified(confirmed: true, at: epoch + 30, tick: 30)?.celsius == -23)
    #expect(probe.verified(confirmed: true, at: epoch + 105, tick: 105) == nil)
    #expect(probe.verified(confirmed: true, at: epoch + 30, tick: 106) == nil)
    probe.receive(try reading(60, "414636"), advertised: true)
    #expect(!probe.stable)
    for response in ["414600", "4146FF"] {
        probe.receive(try reading(90, response), advertised: true)
        #expect(probe.candidate(at: epoch + 90, tick: 90) == nil)
        probe = AmbientProbe()
    }
    for quality in [DriveReading.Quality.noData, .unsupported, .malformed, .ambiguous] {
        probe.receive(first, advertised: true)
        probe.receive(DriveReading(signal: .ambient, value: -24, bytes: [16], timestamp: epoch + 30,
                                   monotonic: 30, quality: quality), advertised: true)
        #expect(probe.candidate(at: epoch + 30, tick: 30) == nil)
        #expect(!probe.stable)
    }
    probe.receive(try .decode(.intake, response: "410F10", timestamp: epoch, monotonic: 0), advertised: true)
    #expect(probe.last == nil)
    probe.receive(first, advertised: false)
    #expect(probe.last == nil)
}

@Test func openMeteoValidatesTimeUnitsCityAndCoarseRequest() throws {
    let response = #"{"utc_offset_seconds":0,"current_units":{"time":"unixtime","interval":"seconds","temperature_2m":"°C"},"current":{"time":1797883200,"interval":900,"temperature_2m":-19.6}}"#
    let air = try OutsideWeather.parse(Data(response.utf8), city: .miass, now: epoch + 600)
    #expect(air.date == epoch && air.degrees == "−20 °C" && air.city == "Миасс")
    #expect(air.fresh(at: epoch + 1799) && !air.fresh(at: epoch + 1800))
    for (input, time) in [(response, epoch - 1), (response, epoch + 1800),
                          (response.replacingOccurrences(of: "°C", with: "°F"), epoch),
                          (response.replacingOccurrences(of: "-19.6", with: "null"), epoch),
                          (response.replacingOccurrences(of: "-19.6", with: "216"), epoch)] {
        #expect(throws: (any Error).self) { try OutsideWeather.parse(Data(input.utf8), city: nil, now: time) }
    }
    let url = try #require(OutsideWeather.forecastURL(latitude: 55.04552, longitude: 60.10756, nearby: true))
    #expect(url.absoluteString.contains("latitude=55.0&longitude=60.1&"))
    #expect(OutsideWeather.forecastURL(latitude: .nan, longitude: 0, nearby: false) == nil)
    let search = try #require(OutsideWeather.searchURL("Миасс&latitude=0"))
    #expect(!search.absoluteString.contains("&latitude="))
    let cities = try OutsideWeather.cities(Data(#"{"results":[{"name":"Миасс","latitude":55.04552,"longitude":60.10756}]}"#.utf8))
    #expect(cities.first?.name == "Миасс")
}

@Test func outsidePriorityFreshnessAndActivityPayload() throws {
    let obd = OutsideTemperature(celsius: -24, date: epoch, source: .obd)
    let city = OutsideTemperature(celsius: -22, date: epoch - 600, source: .city, city: "Миасс")
    let nearby = OutsideTemperature(celsius: -21, date: epoch - 900, source: .nearby)
    #expect(OutsideMode.automatic.select(obd: obd, weather: nearby, at: epoch) == obd)
    #expect(OutsideMode.automatic.select(obd: obd, weather: city, at: epoch + 80) == city)
    #expect(OutsideMode.cityFirst.select(obd: obd, weather: city, at: epoch) == city)
    #expect(OutsideMode.nearbyFirst.select(obd: obd, weather: nearby, at: epoch) == nearby)
    #expect(OutsideMode.nearbyFirst.select(obd: obd, weather: city, at: epoch) == obd)
    #expect(OutsideMode.off.select(obd: obd, weather: city, at: epoch) == nil)
    #expect(OutsideMode.obdOnly.select(obd: nil, weather: nearby, at: epoch) == nil)
    var buffer = CarPlayActivityBuffer()
    buffer.recordTemperature(Reading(32, at: epoch + 70), level: .normal)
    let data = try JSONEncoder().encode(buffer.state(at: epoch + 70, temperatureOnly: true, outside: obd))
    #expect(data.count < 1024)
    let state = try JSONDecoder().decode(CarPlayActivityState.self, from: data)
    #expect(state.visibleOutside(at: epoch + 71, systemIsStale: false) == obd)
    #expect(state.visibleOutside(at: epoch + 75, systemIsStale: false) == nil)
    #expect(state.temperature(at: epoch + 75, systemIsStale: false) == 32)
    #expect(state.visibleOutside(at: epoch + 71, systemIsStale: true) == nil)
    let stale = buffer.state(at: epoch + 91, temperatureOnly: true, outside: nearby)
    #expect(stale.outside == nil)
    let keys = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(nearby)) as? [String: Any])
    #expect(Set(keys.keys) == Set(["celsius", "date", "source"]))
}

@Test func outsideSurvivesReopeningWithoutCoordinatesOrDuplicateWeatherFrames() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("History.sqlite3")
    let owner = UUID()
    let city = OutsideTemperature(celsius: -21.2, date: epoch - 600, source: .city, city: "Миасс")
    let nearby = OutsideTemperature(celsius: -23, date: epoch, source: .nearby)
    let obd = OutsideTemperature(celsius: -24, date: epoch + 3, source: .obd)
    do {
        let archive = TelemetryArchive(url: url)
        for (i,item) in [city, city, nearby, obd, city, OutsideTemperature(celsius: 0, date: epoch-3500, source: .nearby)].enumerated() {
            var frame = TripFrame(timestamp: epoch + Double(i), monotonic: Double(i), readings: [],
                                  rpm: 850, speed: nil, fuel: nil)
            frame.outside = item
            try await archive.record(owner: owner, frame: frame)
        }
        try await archive.end(owner: owner, reason: "test")
    }
    let reopened = TelemetryArchive(url: url)
    let results = try await reopened.outsideHistory(trip: 1)
    #expect(results == [obd,nearby,city])
    let db = try DriveSQL(url: url)
    #expect(try db.scalar("SELECT COUNT(*) FROM reading") == 0)
    #expect(try db.scalar("SELECT COUNT(*) FROM pragma_table_info('outside_sample') WHERE name NOT IN ('trip_id','source','utc','first_seen','degrees','city')") == 0)
}
