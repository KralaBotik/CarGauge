import Foundation
import Testing
@testable import CarGaugeCore

private let lost = Date(timeIntervalSince1970: 1_800_000_000)

private func interrupted() -> AdapterStandby {
    var plan = AdapterStandby(adapter: UUID())
    plan.manualStart()
    plan.engineObserved()
    plan.release(at: lost, linkLost: true)
    return plan
}

@Test func failedConnectAndFailedHandshakeSpendOnePersistedBudget() throws {
    var plan = interrupted()
    let id = plan.adapter
    #expect(plan.retryDrive(at: lost + 10) == false)
    #expect(plan.retryDrive(at: lost + 15) == true)
    #expect(plan.delay(at: lost + 15) == 20)
    let bytes = try JSONEncoder().encode(plan)
    plan = try JSONDecoder().decode(AdapterStandby.self, from: bytes)
    plan.restore(at: lost + 20)
    #expect(plan.delay(at: lost + 20) == 15)
    #expect(plan.retryDrive(at: lost + 20) == false)
    #expect(plan.takeConnection(id, verified: id, at: lost + 35) == true)
    #expect(plan.retryDrive(at: lost + 41) == true)
    #expect(plan.delay(at: lost + 41) == 40)
    #expect(plan.recovery?.attempt == 3)
    #expect(plan.retryDrive(at: lost + 81) == false)
    plan.release(at: lost + 81, linkLost: false)
    #expect(plan.delay(at: lost + 81) == AdapterStandby.sleepAllowance)
    #expect(!plan.recoveringDrive && plan.recovery == nil)
    #expect(plan.takeConnection(id, verified: id, at: lost + 2182) == true)
    plan.release(at: lost + 2183, linkLost: false)
    #expect(plan.phase == .held)
}

@Test func intermittentEngineFramesCannotMintUnlimitedRetries() {
    var plan = interrupted()
    let id = plan.adapter
    for (index, seconds) in [15.0, 37, 79].enumerated() {
        let now = lost + seconds
        #expect(plan.takeConnection(id, verified: id, at: now) == true)
        plan.engineObserved()
        #expect(plan.recovery?.attempt == index + 1)
        let retry = plan.retryDrive(at: now + 2)
        #expect(retry == (index < 2))
    }
    plan.release(at: lost + 82, linkLost: true)
    #expect(plan.delay(at: lost + 82) == AdapterStandby.sleepAllowance)
}

@Test func stableRecoveryNeedsRecentConsecutiveEngineSamplesAndTime() {
    var plan = interrupted()
    let id = plan.adapter
    #expect(plan.takeConnection(id, verified: id, at: lost + 15) == true)
    plan.engineObserved()
    var stability = RecoveryStability()
    for _ in 0..<20 { #expect(stability.observe(.running, at: 1) == false) }
    for tick in 2...12 { #expect(stability.observe(.running, at: Double(tick)) == false) }
    #expect(stability.observe(.running, at: 40) == false)
    #expect(stability.observe(.insufficient, at: 41) == false)
    for tick in stride(from: 42, through: 70, by: 2) {
        #expect(stability.observe(.running, at: Double(tick)) == false)
    }
    #expect(stability.observe(.running, at: 72) == true)
    plan.stableDriveObserved()
    plan.release(at: lost + 90, linkLost: true)
    #expect(plan.recovery?.attempt == 1 && plan.delay(at: lost + 90) == 15)
}

@Test func stalePendingConnectClockRollbackStopAndZeroDoNotRenewDrive() {
    var plan = interrupted()
    let id = plan.adapter
    #expect(plan.retryDrive(at: lost - 1) == false)
    #expect(plan.retryDrive(at: lost + 105) == false)
    #expect(plan.takeConnection(id, verified: id, at: lost + 28_800) == true)
    #expect(plan.recovery == nil && !plan.recoveringDrive)
    plan.manualStop()
    #expect(plan.retryDrive(at: lost + 28_805) == false)
    plan = interrupted()
    plan.release(at: lost + 16, linkLost: false)
    #expect(plan.recovery == nil && !plan.recoveringDrive)
}

@Test func backgroundRetrySurvivesEarlyFailureRelaunchAndHasOneBudget() throws {
    var plan = AdapterStandby(adapter: UUID())
    plan.manualStart()
    plan.engineObserved()
    #expect(plan.beginBackgroundRecovery(at: lost) == true)
    #expect(plan.delay(at: lost) == 2)
    var now = lost
    for wait in [8, 15, 20, 40] {
        plan = try JSONDecoder().decode(AdapterStandby.self, from: JSONEncoder().encode(plan))
        plan.restore(at: now)
        #expect(plan.retryDrive(at: now) == false)
        #expect(plan.retryDrive(at: now, pendingFailed: true) == true)
        #expect(plan.delay(at: now) == Double(wait))
        now += 1
    }
    #expect(plan.retryDrive(at: now, pendingFailed: true) == false)
    plan.manualStop()
    plan.restore(at: now)
    #expect(plan.tripSignal(verified: plan.adapter, running: false, at: now + 500) == .ignore)
    #expect(plan.retryDeparture(at: now, pendingFailed: true) == false)
}

@Test func freshDepartureAfterExpiredDriveDoesNotRenewOnDuplicateSignal() throws {
    var plan = AdapterStandby(adapter: UUID())
    let id = plan.adapter
    plan.manualStart()
    plan.engineObserved()
    #expect(plan.beginBackgroundRecovery(at: lost) == true)
    let signal = lost + 170.337
    #expect(plan.tripSignal(verified: id, running: false, at: signal) == .awaitAdapter)
    #expect(plan.recovery == nil)
    var now = signal
    for delay in [1, 3, 8, 20] {
        #expect(plan.retryDeparture(at: now, pendingFailed: true) == true)
        #expect(plan.delay(at: now) == Double(delay))
        plan = try JSONDecoder().decode(AdapterStandby.self, from: JSONEncoder().encode(plan))
        plan.restore(at: now)
        #expect(plan.tripSignal(verified: id, running: false, at: now) == .duplicate)
        now += Double(delay)
    }
    #expect(plan.retryDeparture(at: now) == false)
    #expect(plan.takeConnection(id, verified: id, at: now) == true)
    plan.engineObserved()
    #expect(plan.departureRetries == nil)
    plan.release(at: now, linkLost: false)
    #expect(plan.delay(at: now) == 2100)
    #expect(plan.retryDeparture(at: now + 2100) == false)
}
