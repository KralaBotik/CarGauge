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

@Test func ambientUsesSpareSerialBudgetInBackground() {
    var plan = VehiclePollPlan()
    for page in OBDSupportPage.allCases {
        plan.record(page: page, bits: VehiclePollPlan.referenceMasks[page.base]!)
    }
    var sent = [Double]()
    for t in stride(from: 0, to: 600, by: 2) {
        let now = Double(t)
        let turn = plan.next(at: now, background: true, timeBudget: 0.61)
        for signal in turn {
            plan.started(signal, at: now)
            plan.completed(signal, at: now + 0.15, received: true)
            if signal == .ambient { sent.append(now) }
        }
    }
    print("0146 / 600s background", sent)
    #expect(sent.count >= 17)
    #expect((sent.first ?? 600) < 15)
    for (a,b) in zip(sent,sent.dropFirst()) { #expect((30...36).contains(b-a)) }
    #expect(!plan.next(at: 700, background: true, excluding: [.ambient]).contains(.ambient))
    #expect(plan.next(at: 702, background: true, timeBudget: 0.01).isEmpty)
}

@Test func actualAmbientResponsesAdvanceOnlyOnWire() throws {
    var probe = AmbientProbe()
    var stats = AmbientResponses()
    func sample(_ seconds: Double, _ response: String = "41 46 16") throws -> DriveReading {
        try .decode(.ambient, response: response, timestamp: epoch + seconds, monotonic: seconds)
    }
    for i in 0...6 {
        let t = Double(i * 30)
        let r = try sample(t)
        probe.receive(r, advertised: true)
        stats.record(r)
        stats.record(r)
        let raw = try #require(probe.display(confirmed: false, at: epoch + t, tick: t))
        #expect(raw.celsius == -18 && !raw.checkedECU)
        #expect(raw.caption.contains("не проверено"))
        #expect(raw.date == epoch + t)
        #expect(stats.successes == i+1 && stats.unchangedSeconds == t)
        #expect(stats.lastSuccess?.ambientReply == "41 46 16")
    }
    #expect(probe.display(confirmed: true, at: epoch + 180, tick: 180)?.checkedECU == true)
    #expect(probe.display(confirmed: false, at: epoch + 255, tick: 255) == nil)
    #expect(stats.unchangedSeconds == 180)
    stats.record(try sample(270))
    #expect(stats.unchangedSeconds == 0)
    for (i,q) in [DriveReading.Quality.noData, .malformed, .ambiguous, .timeout, .linkFailure].enumerated() {
        let t = 300 + Double(i)
        let r = DriveReading(signal: .ambient, value: nil, bytes: [], timestamp: epoch + t, monotonic: t, quality: q)
        stats.record(r)
        probe.receive(r, advertised: true)
        #expect(probe.display(confirmed: false, at: epoch+t, tick: t) == nil)
    }
    #expect(stats.lastFailed && stats.failures == 5 && stats.successes == 8)
    #expect(stats.lastSuccess?.timestamp == epoch + 270)
    stats.record(try sample(335, "414614"))
    stats.record(try sample(365, "414618"))
    #expect(stats.minimum == -20 && stats.maximum == -16 && stats.unchangedSeconds == 0)
}

@Test func airHistorySeparatesRawECUFromTrustedInputsAndCachedWeather() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("History.sqlite3")
    let owner = UUID()
    let weather = OutsideTemperature(celsius: -19.1, date: epoch - 60, source: .city, city: "Миасс")
    do {
        let archive = TelemetryArchive(url: url)
        for t in [0.0,30,60,90] {
            let time = epoch + t
            let ecu = try DriveReading.decode(.ambient, response: "414616", timestamp: time, monotonic: t)
            let inlet = try DriveReading.decode(.intake, response: "410F28", timestamp: time, monotonic: t)
            let failed = DriveReading(signal: .ambient, value: nil, bytes: [], timestamp: time, monotonic: t, quality: .timeout)
            var frame = TripFrame(timestamp: time, monotonic: t, readings: [inlet, t == 60 ? failed : ecu],
                                  rpm: 850, speed: nil, fuel: nil)
            frame.outside = t == 60 ? weather : OutsideTemperature(celsius: -18, date: time, source: .obd, checked: t == 90)
            frame.outsideWeather = weather
            try await archive.record(owner: owner, frame: frame)
        }
        try await archive.end(owner: owner, reason: "test")
    }
    let reopened = TelemetryArchive(url: url)
    let selected = try await reopened.outsideHistory(trip: 1)
    #expect(selected.count == 4 && selected.first?.checkedECU == true)
    #expect(selected.filter { $0.source == .obd && !$0.checkedECU }.count == 2)
    let db = try DriveSQL(url: url)
    #expect(try db.scalar("SELECT COUNT(*) FROM outside_sample WHERE source='obd'") == 1)
    let report = try await reopened.airComparison(trip: 1)
    let air = report.points.filter { $0.channel == .ambient }
    #expect(air.map(\.quality) == ["unverifiedECU","unverifiedECU","timeout","ownerChecked"])
    #expect(air[0].payloadHex == "16" && air[2].celsius == nil)
    #expect(report.points.filter { $0.channel == .intake && $0.celsius == 0 }.count == 4)
    #expect(report.points.filter { $0.channel == .weather }.count == 1)
    let json = String(decoding: try report.json(), as: UTF8.self)
    #expect(json.contains("Миасс") && json.contains("0146") && json.contains("010F") && json.contains("Open-Meteo"))
    #expect(!json.contains("latitude") && !json.contains("longitude"))
}
