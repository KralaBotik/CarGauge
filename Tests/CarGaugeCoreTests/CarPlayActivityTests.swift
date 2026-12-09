import Foundation
import Testing
@testable import CarGaugeCore

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

@Test func activityExpiresFuelIndependentlyAndSameTemperatureCanBeFresh() {
    var buffer = CarPlayActivityBuffer()
    buffer.recordTemperature(Reading(92, at: epoch), level: .normal)
    buffer.recordFuel(.init(value: 7.4, unit: .litresPer100km, observedAt: epoch, expiresAt: epoch + 12))
    let state = buffer.state(at: epoch)
    #expect(state.temperature(at: epoch + 13, systemIsStale: false) == 92)
    #expect(state.currentFuel(at: epoch + 13, systemIsStale: false) == nil)
    #expect(state.temperature(at: epoch + 20, systemIsStale: false) == nil)
    buffer.recordTemperature(Reading(92, at: epoch + 18), level: .normal)
    let newer = buffer.state(at: epoch + 18)
    #expect(newer.sampleDate == epoch + 18)
    #expect(newer.temperature(at: epoch + 30, systemIsStale: false) == 92)
    #expect(newer.temperature(at: epoch + 30, systemIsStale: true) == nil)
}

@Test func activityFuelRequiresValidCalibratedOutputAndCurrentSpeed() throws {
    let rate = FuelRate(litresPerHour: 4, baseLitresPerHour: 3.2, calibration: 1.25, validUntil: 12)
    let moving = DriveReading(signal: .speed, value: 50, bytes: [50], timestamp: epoch, monotonic: 10)
    let stopped = DriveReading(signal: .speed, value: 0, bytes: [0], timestamp: epoch, monotonic: 10)
    let display = try #require(CarPlayFuelReading.display(rate: rate, speed: moving, at: epoch, monotonic: 11))
    #expect(display.unit == .litresPer100km)
    #expect(display.value == 8)
    #expect(display.expiresAt == epoch + CarPlayActivityState.fuelLifetime)
    let idle = try #require(CarPlayFuelReading.display(rate: rate, speed: stopped, at: epoch, monotonic: 11))
    #expect(idle.unit == .litresPerHour && idle.value == 4)
    #expect(CarPlayFuelReading.display(rate: rate, speed: nil, at: epoch, monotonic: 11) == nil)
    #expect(CarPlayFuelReading.display(rate: rate, speed: moving, at: epoch, monotonic: 12) == nil)
    let laterRate = FuelRate(litresPerHour: 4, baseLitresPerHour: 3.2, calibration: 1.25, validUntil: 30)
    #expect(CarPlayFuelReading.display(rate: laterRate, speed: moving, at: epoch + 4, monotonic: 14) == nil)
}

@Test func activitySeparatesLinkGapsAndFuelUnitsWithoutInventingPoints() {
    var buffer = CarPlayActivityBuffer()
    func sample(_ seconds: Double, _ value: Double, _ unit: CarPlayFuelUnit) -> CarPlayFuelReading {
        .init(value: value, unit: unit, observedAt: epoch + seconds, expiresAt: epoch + seconds + 12)
    }
    buffer.recordTemperature(Reading(80, at: epoch), level: .normal)
    buffer.recordTemperature(Reading(81, at: epoch + 4), level: .normal)
    buffer.recordFuel(sample(4, 7.5, .litresPer100km))
    buffer.interrupt()
    let lost = buffer.state(at: epoch + 5)
    #expect(lost.coolant == nil && lost.fuel == nil)
    #expect(lost.temperaturePoints.isEmpty && lost.fuelPoints.isEmpty)
    buffer.recordTemperature(Reading(85, at: epoch + 6), level: .normal)
    buffer.recordFuel(sample(6, 8, .litresPer100km))
    let regained = buffer.state(at: epoch + 6)
    #expect(regained.temperaturePoints.map(\.startsSegment) == [true, false, true])
    #expect(regained.fuelPoints.map(\.startsSegment) == [true, true])
    buffer.recordFuel(sample(7, 0.8, .litresPerHour))
    #expect(buffer.state(at: epoch + 7).fuelPoints.map(\.value) == [0.8])
    buffer.recordFuel(nil)
    buffer.recordFuel(sample(9, 0.9, .litresPerHour))
    #expect(buffer.state(at: epoch + 9).fuelPoints.map(\.startsSegment) == [true, true])
}

@Test func missingCoolantReplyDoesNotInvalidateAnIndependentFuelEstimate() {
    var buffer = CarPlayActivityBuffer()
    buffer.recordTemperature(Reading(92, at: epoch), level: .normal)
    buffer.recordFuel(.init(value: 7.4, unit: .litresPer100km, observedAt: epoch, expiresAt: epoch + 12))
    buffer.invalidateTemperature()
    let state = buffer.state(at: epoch + 3)
    #expect(state.temperature(at: epoch + 3, systemIsStale: true) == nil)
    #expect(state.currentFuel(at: epoch + 3, systemIsStale: true)?.value == 7.4)
    buffer.recordTemperature(Reading(92, at: epoch + 6), level: .normal)
    #expect(buffer.state(at: epoch + 6).temperaturePoints.map(\.startsSegment) == [true, true])
}

@Test func activityPayloadIsBoundedAndCompatibleWithPreviousRelease() throws {
    var buffer = CarPlayActivityBuffer()
    for seconds in 0...400 {
        let now = epoch + Double(seconds)
        let temperature = seconds == 328 ? 117.0 : 80 + Double(seconds % 7)
        buffer.recordTemperature(Reading(temperature, at: now), level: .normal)
        buffer.recordFuel(.init(value: 5 + Double(seconds % 9) / 3, unit: .litresPer100km,
                                observedAt: now, expiresAt: now + 12))
    }
    let state = buffer.state(at: epoch + 400,
                            diagnostics: .init(publication: 12345, ble: "Подключён", obd: "Есть ответ"))
    #expect(state.temperaturePoints.count <= 22 && state.fuelPoints.count <= 14)
    #expect(state.temperaturePoints.allSatisfy { (0...300).contains($0.ageSeconds) })
    #expect(state.fuelPoints.allSatisfy { (0...60).contains($0.ageSeconds) })
    #expect(state.temperaturePoints.contains { $0.value == 117 })
    let encoded = try JSONEncoder().encode(state)
    #expect(encoded.count < 3500)
    #expect(try JSONDecoder().decode(CarPlayActivityState.self, from: encoded) == state)
    struct OldState: Encodable { let coolant: Int; let sampleDate: Date; let level: ThermalLevel }
    let old = try JSONEncoder().encode(OldState(coolant: 91, sampleDate: epoch, level: .normal))
    let migrated = try JSONDecoder().decode(CarPlayActivityState.self, from: old)
    #expect(migrated.temperature(at: epoch, systemIsStale: false) == 91)
    #expect(migrated.fuel == nil && migrated.diagnostics == nil)
}

@Test func cadenceAndPendingRequestsAreIndependentOfUnchangedReadings() {
    var clock = CarPlayPublicationClock()
    #expect(clock.shouldPublish(at: 0, level: .normal))
    clock.published(at: 0, level: .normal)
    #expect(!clock.shouldPublish(at: 7, level: .normal))
    #expect(clock.shouldPublish(at: 7, level: .warning))
    #expect(clock.shouldPublish(at: 8, level: .normal))
    clock.resetSpacing()
    #expect(clock.shouldPublish(at: 1, level: .normal))

    var gate = CarPlayActivityStartGate()
    let reserved = gate.reserve(hasActiveHandle: false)
    let duplicate = gate.reserve(hasActiveHandle: false)
    #expect(reserved && !duplicate)
    gate.release()
    let alreadyActive = gate.reserve(hasActiveHandle: true)
    let restarted = gate.reserve(hasActiveHandle: false)
    #expect(!alreadyActive && restarted)
}

@Test func extendedBackgroundWorkRequiresTheRightSessionAndRemainsBounded() {
    #expect(VehicleSessionPolicy.backgroundTime(hasLiveActivity: true, supportsActivityBluetooth: true) == 7800)
    #expect(VehicleSessionPolicy.backgroundTime(hasLiveActivity: false, supportsActivityBluetooth: true) == 1800)
    #expect(VehicleSessionPolicy.backgroundTime(hasLiveActivity: true, supportsActivityBluetooth: false) == 1800)
    for (activity, supported, verified, observed, selecting, expected) in [
        (true, true, true, true, false, true), (true, true, true, true, true, false),
        (true, true, true, false, false, false), (true, true, false, true, false, false),
        (true, false, true, true, false, false), (false, true, true, true, false, false)
    ] {
        #expect(VehicleSessionPolicy.allowsBackgroundReconnect(hasLiveActivity: activity,
            supportsActivityBluetooth: supported, hasVerifiedTarget: verified, observedOnSession: observed,
            selectingAdapter: selecting) == expected)
    }
    var budget = VehicleRetryBudget()
    let firstRetry = budget.nextDelay(inForeground: false, allowsBackgroundRecovery: true)
    #expect(firstRetry == 2)
    for _ in 0..<9 { budget.didCompleteCycle() }
    let secondRetry = budget.nextDelay(inForeground: false, allowsBackgroundRecovery: true)
    #expect(secondRetry == 8)
    let exhausted = budget.nextDelay(inForeground: false, allowsBackgroundRecovery: true)
    #expect(exhausted == nil)
    for _ in 0..<10 { budget.didCompleteCycle() }
    let foregroundRetry = budget.nextDelay(inForeground: true)
    #expect(foregroundRetry == 1)
}

@Test func dashboardGraphToleratesAnOccasionalSlowCycleButRespectsExplicitLoss() {
    var history = WarmupHistory()
    history.append(Reading(85, at: epoch), maximumGap: 8)
    history.append(Reading(86, at: epoch + 6), maximumGap: 8)
    history.interrupt()
    history.append(Reading(86, at: epoch + 7), maximumGap: 8)
    history.append(Reading(87, at: epoch + 25), maximumGap: 8)
    #expect(history.points.map(\.segment) == [0, 0, 1, 2])
}
