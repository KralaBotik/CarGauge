import Foundation
import Testing
@testable import CarGaugeCore

@Test func dailyGoalIsIndependentOfThermalAndDiagnosticThresholds() throws {
    let guide = CoolantGuide()
    #expect(guide.goal == 40)
    for temperature in [35, 39] {
        #expect(guide.stage(for: temperature, alert: .normal) == .warming)
    }
    for temperature in [40, 43, 60, 79] {
        #expect(guide.stage(for: temperature, alert: .normal) == .reached)
        #expect(ThermalThresholds.standard.state(at: Double(temperature), alert: .normal) == .warmingUp)
    }
    #expect(guide.stage(for: 80, alert: .normal) == .operating)
    #expect(guide.stage(for: 102, alert: .warning) == .warning)
    #expect(guide.stage(for: 114, alert: .critical) == .critical)
    #expect(guide.stage(for: nil, alert: .critical) == nil)
    let thresholds = try #require(ThermalThresholds.standard.setting(.operating, to: 65))
    #expect(CoolantGuide(goal: 70, thresholds: thresholds).goal == 65)
    #expect(CoolantGuide(goal: 55, thresholds: thresholds).stage(for: 50, alert: .normal) == .warming)
    #expect(CoolantGuide(goal: 55, thresholds: thresholds).stage(for: 65, alert: .normal) == .operating)
}

@Test func phoneGuideTravelsInActivityWithoutSharedPreferences() throws {
    let now = Date()
    var buffer = CarPlayActivityBuffer()
    buffer.recordTemperature(Reading(49, at: now), level: .normal)
    let guide = CoolantGuide(goal: 45)
    let state = buffer.state(at: now, temperatureOnly: true, guide: guide)
    let encoded = try JSONEncoder().encode(state)
    #expect(encoded.count < 512)
    let decoded = try JSONDecoder().decode(CarPlayActivityState.self, from: encoded)
    #expect(decoded.guide == guide)
    for age in [0.0, 19.0, 20.0] {
        let value = decoded.temperature(at: now + age, systemIsStale: false)
        #expect(decoded.guide?.stage(for: value, alert: decoded.level) == (age < 20 ? .reached : nil))
    }
    let old = try JSONDecoder().decode(CarPlayActivityState.self, from: Data(#"{"coolant":92,"level":"normal"}"#.utf8))
    #expect(old.guide == nil)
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
