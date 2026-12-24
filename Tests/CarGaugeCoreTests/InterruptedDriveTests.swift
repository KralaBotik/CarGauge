import Foundation
import Testing
@testable import CarGaugeCore

private let start = Date(timeIntervalSince1970: 1_798_000_000)

@Test(arguments: [30.0, 60, 90, 139, 180, 300, 600])
func interruptionPermitsOnlyAProbeAndDoesNotFreshenRPM(seconds: Double) {
    var evidence = EngineEvidenceWindow(start: 0)
    evidence.observe(.running, now: 1)
    #expect(evidence.canRevalidate(at: seconds + 1))
    #expect(evidence.expired(at: seconds + 1) == (seconds >= 60))
    evidence.disconnected(at: seconds + 1)
    #expect(evidence.lostWhileRunning == (seconds < 60))
    #expect(evidence.recoveryRemaining(at: seconds + 1) == max(0, 60 - seconds))
    #expect(!evidence.canRevalidate(at: seconds + 2))
}

@Test func interruptedDriveNeedsRealPreviousEvidenceAndHasFiniteRecheck() {
    var evidence = EngineEvidenceWindow(start: 0)
    #expect(!evidence.canRevalidate(at: 139))
    evidence.observe(.running, now: 1)
    #expect(!evidence.canRevalidate(at: 0))
    #expect(!evidence.canRevalidate(at: 2))
    #expect(!evidence.canRevalidate(at: 2100))
    var missing = evidence
    for tick in stride(from: 3.0, through: 61, by: 2) {
        missing.observe(.insufficient, now: tick)
    }
    #expect(!missing.canRevalidate(at: 61))
    #expect(!missing.canRevalidate(at: 200))
    var stopped = evidence
    stopped.observe(.stopped, now: 2)
    #expect(!stopped.canRevalidate(at: 141))
    evidence.observe(.insufficient, now: 140)
    #expect(evidence.canRevalidate(at: 141))
    evidence.observe(.insufficient, now: 149)
    #expect(!evidence.canRevalidate(at: 150))
    #expect(!evidence.canRevalidate(at: 300))
}

private func exhausted() -> AdapterStandby {
    var plan = AdapterStandby(adapter: UUID())
    plan.manualStart()
    plan.engineObserved()
    #expect(plan.beginBackgroundRecovery(at: start) == true)
    for n in 1...4 {
        #expect(plan.retryDrive(at: start + Double(n), pendingFailed: true) == true)
    }
    #expect(plan.retryDrive(at: start + 5, pendingFailed: true) == false)
    plan.release(at: start + 5, linkLost: false, exhaustedDrive: true)
    return plan
}

@Test func foregroundProbeIsSingleUseEvenAfterRelaunchAndTransientHold() throws {
    var plan = exhausted()
    let id = plan.adapter
    #expect(plan.delay(at: start + 5) == 2100)
    plan.hold(preserveForegroundProbe: true)
    plan = try JSONDecoder().decode(AdapterStandby.self, from: JSONEncoder().encode(plan))
    plan.restore(at: start + 6)
    #expect(plan.takeForegroundProbe(verified: UUID(), at: start + 7) == false)
    #expect(plan.takeForegroundProbe(verified: id, at: start - 1) == false)
    var expired = plan
    #expect(expired.takeForegroundProbe(verified: id, at: start + 2100) == false)
    #expect(plan.takeForegroundProbe(verified: id, at: start + 10) == true)
    #expect(plan.phase == .waiting && plan.delay(at: start + 10) == 0)
    #expect(!plan.hasSpare && plan.recovery?.validationOnly == true && !plan.recoveringDrive)
    #expect(plan.takeForegroundProbe(verified: id, at: start + 11) == false)
    #expect(plan.takeConnection(id, verified: id, at: start + 12) == true)
    plan.release(at: start + 13, linkLost: false)
    #expect(plan.phase == .held)
    #expect(plan.takeForegroundProbe(verified: id, at: start + 14) == false)
}

@Test func foregroundNeverOverridesParkingOrManualStopOrActiveBudget() {
    var plan = exhausted()
    let id = plan.adapter
    var permanent = plan
    permanent.hold()
    #expect(permanent.takeForegroundProbe(verified: id, at: start + 6) == false)
    plan.manualStop()
    #expect(plan.takeForegroundProbe(verified: id, at: start + 6) == false)
    plan.manualStart()
    plan.engineObserved()
    plan.release(at: start + 7, linkLost: false)
    #expect(plan.takeForegroundProbe(verified: id, at: start + 8) == false)
    plan.manualStart()
    plan.engineObserved()
    #expect(plan.beginBackgroundRecovery(at: start + 10) == true)
    #expect(plan.takeForegroundProbe(verified: id, at: start + 11) == false)
    #expect(plan.takeForegroundProbe(verified: id, at: start + 140) == true)
    #expect(plan.takeForegroundProbe(verified: id, at: start + 141) == false)
}

@Test func expiredVoltageCooldownStillRequiresPrimaryFramesOnThisLink() {
    var policy = SupplementaryRecovery()
    #expect(policy.allowsVoltage)
    policy.record(.adapterVoltage, at: 139)
    policy.retryDue(at: 300)
    #expect(policy.skippedSensors.isEmpty && !policy.allowsVoltage)
    policy.beginLink()
    for _ in 0..<2 { policy.primaryPair(running: true) }
    policy.primaryPair(running: false)
    policy.primaryPair(running: true)
    #expect(!policy.allowsVoltage)
    policy.beginLink()
    for n in 1...3 {
        policy.primaryPair(running: true)
        #expect(policy.allowsVoltage == (n == 3))
    }
    policy.received(.voltage)
    policy.beginLink()
    #expect(policy.allowsVoltage)
}

@Test func foregroundRescueDoesNotBuyAnotherRetryChainOnOneFrame() throws {
    var plan = exhausted()
    let id = plan.adapter
    #expect(plan.takeForegroundProbe(verified: id, at: start + 10) == true)
    plan = try JSONDecoder().decode(AdapterStandby.self, from: JSONEncoder().encode(plan))
    #expect(plan.takeConnection(id, verified: id, at: start + 12) == true)
    plan.engineObserved()
    var stable = plan
    #expect(plan.retryDrive(at: start + 13, pendingFailed: true) == false)
    #expect(plan.beginBackgroundRecovery(at: start + 13) == false)
    plan.release(at: start + 13, linkLost: false, exhaustedDrive: true)
    #expect(plan.takeForegroundProbe(verified: id, at: start + 15) == false)
    stable.stableDriveObserved()
    #expect(stable.beginBackgroundRecovery(at: start + 50) == true)
}

@Test func overnightForegroundProbeStartsNewClockWithoutEarningNewBudget() throws {
    for delay: Double in [20, 120, 600, 28_800] {
        var plan = exhausted()
        let id = plan.adapter
        #expect(plan.takeForegroundProbe(verified: id, at: start + 10) == true)
        let handoff = start + 10 + delay
        #expect(plan.takeConnection(id, verified: id, at: handoff) == true)
        #expect(plan.continuesInterruptedDrive(at: handoff) == (delay < 120))
        plan.engineObserved()
        #expect(plan.retryDrive(at: handoff + 1, pendingFailed: true) == false)
        #expect(plan.beginBackgroundRecovery(at: handoff + 1) == false)
    }
}

@Test func reattachStaleActivityOnlyToTheSameDriveInsideOriginalDeadline() throws {
    let adapter = UUID()
    var plan = AdapterStandby(adapter: adapter)
    plan.manualStart()
    plan.engineObserved()
    let binding = [adapter.uuidString, "card"]
    var ordinary = plan
    ordinary.restore(at: start)
    #expect(ordinary.canReattachCard(verified: adapter, binding: binding, handleID: "card", sampleDate: start-90, at: start))
    #expect(!ordinary.canReattachCard(verified: adapter, binding: binding, handleID: "card", sampleDate: start-91, at: start))
    #expect(!ordinary.canReattachCard(verified: adapter, binding: binding, handleID: "card", sampleDate: nil, at: start))
    #expect(plan.beginBackgroundRecovery(at: start) == true)
    plan = try JSONDecoder().decode(AdapterStandby.self, from: JSONEncoder().encode(plan))
    plan.restore(at: start+10)
    #expect(plan.recovery?.remaining(at: start+10) == 110)
    for date in [nil, start-139] {
        #expect(plan.canReattachCard(verified: adapter, binding: binding, handleID: "card", sampleDate: date, at: start+10))
        #expect(!plan.canReattachCard(verified: adapter, binding: binding, handleID: "other", sampleDate: date, at: start+10))
        #expect(!plan.canReattachCard(verified: UUID(), binding: binding, handleID: "card", sampleDate: date, at: start+10))
        #expect(!plan.canReattachCard(verified: adapter, binding: binding, handleID: "card", sampleDate: date, at: start+120))
    }
    plan.manualStop()
    #expect(!plan.canReattachCard(verified: adapter, binding: binding, handleID: "card", sampleDate: start, at: start+11))
}

@Test func lateCallbackCannotRewriteLastOnTimeBLEStage() {
    var exchange = BLEExchangeProgress(timeout: 3, at: 0)
    #expect(exchange.stage == .writeQueued)
    exchange.note(.wrote(ack: true), at: 0.125)
    #expect(exchange.stage == .awaitingAck)
    exchange.note(.fragment, at: 0.25)
    var ackFirst = exchange
    ackFirst.note(.acknowledged, at: 0.5)
    #expect(ackFirst.stage == .partialFrame)
    ackFirst.note(.prompt, at: 139)
    #expect(ackFirst.stage == .partialFrame)
    exchange.note(.prompt, at: 0.375)
    #expect(exchange.stage == .frameAwaitingAck)
    exchange.note(.acknowledged, at: 0.5)
    exchange.note(.delivered, at: 139)
    #expect(exchange.stage == .settlingFrame)
    #expect(exchange.timing(at: 139).quietMS == 138_500)
    #expect(exchange.timing(at: 139).overdueMS == 136_000)
    var noAck = BLEExchangeProgress(timeout: 3, at: 0)
    noAck.note(.wrote(ack: false), at: 0)
    #expect(noAck.stage == .awaitingPrompt)
    noAck.note(.prompt, at: 0.125)
    noAck.note(.delivered, at: 0.25)
    #expect(noAck.stage == .delivered)
}
