import Foundation
import Testing
@testable import CarGaugeCore

@Test func allCoolantValuesHaveOnePersonalState() {
    let labels = ["Замёрзла","Холодная","Прогреваемся","Потихоньку","До 3000 об/мин",
                  "Рабочая температура","Высокая температура","Перегрев"]
    let icons = ["🥶","🧊","☕","🐢","🚗","😎","⚠️","🚨"]
    let scale = CoolantScale.standard
    for degree in -40...215 {
        let index = [0,20,40,60,80,105,115].filter { degree >= $0 }.count
        let band = scale.band(at: degree)
        #expect(band.badge.title == labels[index] && band.badge.emoji == icons[index])
        #expect(scale.bands.indices.filter { (scale.bands[$0].lower...scale.upper(at: $0)).contains(degree) } == [index])
    }
    #expect(ThermalThresholds.standard.state(at: 40, alert: .normal) == .warmingUp)
}

@Test func upwardCrossingsAreImmediateAndGapsResetOnlyCosmeticHysteresis() {
    var now = Date()
    var engine = CoolantDisplay()
    func sample(_ n: Int, _ level: ThermalLevel = .normal) -> CoolantBadge? {
        now.addTimeInterval(1)
        return engine.update(Reading(Double(n), at: now), at: now, scale: .standard, alert: level)
    }
    for edge in [0,20,40,60,80,105,115] {
        let high = CoolantScale.standard.band(at: edge).badge
        let low = CoolantScale.standard.band(at: edge - 1).badge
        #expect(sample(edge - 1) == low)
        #expect(sample(edge) == high)
        #expect(sample(edge - 1) == high)
        #expect(sample(edge - 2) == low)
        #expect(sample(edge) == high)
        now.addTimeInterval(8)
        #expect(sample(edge - 1) == low)
        #expect(sample(edge) == high)
        #expect(engine.update(nil, at: now, scale: .standard, alert: .normal) == nil)
        #expect(sample(edge - 1) == low)
    }
    #expect(sample(43, .critical) == .critical)
    #expect(sample(-18, .warning) == .warning)
    #expect(engine.update(Reading(44, at: now - 5), at: now, scale: .standard, alert: .normal) == nil)
    #expect(sample(216) == nil)
}

@Test func scaleEditsRoundTripAndCannotHideAlarms() throws {
    let suite = UUID().uuidString
    let store = try #require(UserDefaults(suiteName: suite))
    defer { store.removePersistentDomain(forName: suite) }
    store.set(64, forKey: "g4fc.warmupGoalC")
    let original = CoolantScale.load(from: store)
    #expect(original == .standard)
    let look = CoolantBadge("👨‍👩‍👧‍👦","Плавный прогрев перед поездкой",.violet,shortTitle: "Прогрев")
    #expect(look.isValid)
    let split = try #require(original.inserting(.init(47, look)))
    #expect(split.upper(at: 3) == 46)
    #expect(split.removing(4) == original)
    #expect(split.removing(0)?.bands.first?.lower == -40)
    #expect(split.inserting(.init(40, look)) == nil)
    #expect(split.editing(4, with: .init(60, look)) == nil)
    #expect(split.editing(0, with: .init(-39, look)) == nil)
    let edited = try #require(split.editing(4, with: .init(49, look)))
    let custom = try #require(edited.editing(8, with: .init(115, look)))
    try custom.save(to: store)
    let restored = CoolantScale.load(from: try #require(UserDefaults(suiteName: suite)))
    #expect(restored == custom && restored.band(at: 49).badge == look)
    #expect(store.integer(forKey: "g4fc.warmupGoalC") == 64)
    var display = CoolantDisplay()
    var monitor = OverheatMonitor()
    for (degrees, expected) in [(105, CoolantBadge.warning),(115,.critical),(113,.critical),(112,.warning),(103,.warning)] {
        let now = Date()
        let reading = Reading(Double(degrees), at: now)
        let level = monitor.update(reading, at: now)
        #expect(display.update(reading, at: now, scale: restored, alert: level) == expected)
    }
    try CoolantScale.standard.save(to: store)
    #expect(CoolantScale.load(from: store) == .standard)
    for invalid in ["", " ", "2", "А", "😎😎"] { #expect(!CoolantBadge.isEmoji(invalid)) }
    for valid in ["🇷🇺","👩🏼‍🔧","🏎️","❤️‍🔥","❄️"] { #expect(CoolantBadge.isEmoji(valid)) }
    #expect(!CoolantBadge("🚗", "x\ny", .teal).isValid)
    #expect(!CoolantBadge("🚗", String(repeating: "я", count: 61), .teal, shortTitle: "OK").isValid)
}

@Test func resolvedBadgeTravelsWithoutPreferencesAndExpiresWithCoolant() throws {
    var buffer = CarPlayActivityBuffer()
    let now = Date()
    let look = CoolantBadge("👩🏼‍🔧", "Особое состояние во время поездки", .violet, shortTitle: "Моя поездка")
    buffer.recordTemperature(Reading(47, at: now), level: .normal)
    let state = buffer.state(at: now, temperatureOnly: true, badge: look)
    let encoded = try JSONEncoder().encode(state)
    #expect(encoded.count < 512)
    let decoded = try JSONDecoder().decode(CarPlayActivityState.self, from: encoded)
    #expect(decoded.visibleBadge(at: now + 19, systemIsStale: false) == look)
    #expect(decoded.visibleBadge(at: now + 20, systemIsStale: false) == nil)
    #expect(decoded.visibleBadge(at: now, systemIsStale: true) == nil)
    #expect(buffer.state(at: now + 20, temperatureOnly: true, badge: look).badge == nil)
    let old = try JSONDecoder().decode(CarPlayActivityState.self, from: Data(#"{"coolant":92,"level":"normal","guide":{"goal":40,"operating":80}}"#.utf8))
    #expect(old.badge?.emoji == "😎")
    let hot = CarPlayActivityState(coolant: 115, sampleDate: now, level: .critical, badge: look)
    #expect(hot.badge == .critical)
}

@Test func temperatureTextContrast() {
    func luminance(_ rgb: Int) -> Double {
        func linear(_ shift: Int) -> Double {
            let channel = Double((rgb >> shift) & 255) / 255
            if channel <= 0.04045 { return channel / 12.92 }
            return pow((channel + 0.055) / 1.055, 2.4)
        }
        return linear(16) * 0.2126 + linear(8) * 0.7152 + linear(0) * 0.0722
    }
    for tint in CoolantTint.allCases {
        for dark in [false, true] {
            let ink = luminance(tint.rgb(dark: dark))
            for bg in dark ? [0x10171F, 0x1A2730, 0x0F1C21, 0] : [0xF1F3F2, 0xE1E8E6, 0xEDF5F2, 0xFFFFFF] {
                let surface = luminance(bg)
                let ratio = (max(ink, surface) + 0.05) / (min(ink, surface) + 0.05)
                #expect(ratio >= 4.5, "\(tint) on \(bg)")
            }
        }
    }
}

@Test func reclassifyingSameCoolantDoesNotRefreshTimeOrResurrectAnInterruptedCard() {
    var buffer = CarPlayActivityBuffer()
    let sample = Reading(110, at: Date())
    buffer.recordTemperature(sample, level: .normal)
    buffer.recordTemperature(sample, level: .warning)
    let fresh = buffer.state(at: sample.timestamp + 1)
    #expect(fresh.level == .warning && fresh.temperaturePoints.count == 1)
    #expect(fresh.coolantExpiresAt == sample.timestamp + CarPlayActivityState.coolantLifetime)
    buffer.invalidateTemperature()
    buffer.recordTemperature(sample, level: .warning)
    #expect(buffer.state(at: sample.timestamp + 2).coolant == nil)
}
