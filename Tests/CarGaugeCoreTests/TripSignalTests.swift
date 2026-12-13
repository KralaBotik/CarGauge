import Foundation
import Testing
@testable import CarGaugeCore

private let parkedAt = Date(timeIntervalSince1970: 1_800_000_000)

private func relaunched(_ saved: AdapterStandby, at date: Date) throws -> AdapterStandby {
    var plan = try JSONDecoder().decode(AdapterStandby.self, from: JSONEncoder().encode(saved))
    plan.restore(at: date)
    return plan
}

@Test(arguments: [5, 15, 420, 480, 840])
func tripAutomationAfterParking(minutes: Int) throws {
    let adapter = UUID()
    var plan = AdapterStandby(adapter: adapter)
    plan.manualStart()
    plan.engineObserved()
    plan.release(at: parkedAt, linkLost: false)
    let departure = parkedAt.addingTimeInterval(Double(minutes * 60))
    plan = try relaunched(plan, at: departure)
    #expect((plan.delay(at: departure) > 0) == (minutes < 35))
    let decision = plan.tripSignal(verified: adapter, running: false, at: departure)
    #expect(decision == (minutes < 35 ? .expedite : .awaitAdapter))
    #expect(plan.phase == .waiting && plan.delay(at: departure) == 0)
    #expect(!plan.hasSpare)
    plan = try relaunched(plan, at: departure + 1)
    let replay = plan.tripSignal(verified: adapter, running: false, at: departure + 2)
    #expect(replay == .duplicate)
    let adopted = plan.takeConnection(adapter, verified: adapter, at: departure + 3)
    #expect(adopted && plan.phase == .checking)
    plan.engineObserved()
    let active = plan
    let join = plan.tripSignal(verified: adapter, running: true, at: departure + 4)
    #expect(join == .join && active == plan)
}

@Test func tripAutomationRequiresConsentAndMatchingSourceAfterUpgrade() throws {
    let id = UUID()
    let old = Data("""
    {"phase":"paused","adapter":"\(id.uuidString)","hasSpare":true,"recoveringDrive":false}
    """.utf8)
    var plan = try JSONDecoder().decode(AdapterStandby.self, from: old)
    plan.restore(at: parkedAt)
    let pause = plan.tripSignal(verified: id, running: false, at: parkedAt)
    #expect(pause == .ignore && plan.phase == .paused && plan.lastTripSignal == nil)
    plan = AdapterStandby(adapter: id)
    for wrong in [nil, UUID()] {
        let rejected = plan.tripSignal(verified: wrong, running: false, at: parkedAt)
        #expect(rejected == .ignore && plan.lastTripSignal == nil)
    }
}

@Test func heldAfterParkedCheckNeedsDistinctExternalEvent() throws {
    let id = UUID()
    var plan = AdapterStandby(adapter: id)
    plan.hold()
    let first = plan.tripSignal(verified: id, running: false, at: parkedAt)
    #expect(first == .awaitAdapter && !plan.hasSpare)
    let taken = plan.takeConnection(id, verified: id, at: parkedAt)
    #expect(taken)
    plan = try relaunched(plan, at: parkedAt + 5)
    #expect(plan.phase == .held)
    let duplicate = plan.tripSignal(verified: id, running: false, at: parkedAt + 10)
    #expect(duplicate == .duplicate && plan.phase == .held)
    let later = plan.tripSignal(verified: id, running: false, at: parkedAt + 300)
    #expect(later == .awaitAdapter && !plan.hasSpare)
    plan.release(at: parkedAt + 330, linkLost: true)
    #expect(plan.phase == .held)
}

@Test func bluetoothMayWakeBeforeAutomationAndNeitherSignalMeansEngineRunning() throws {
    let id = UUID()
    var plan = AdapterStandby(adapter: id)
    plan.manualStart()
    plan.engineObserved()
    let restored = parkedAt + 8 * 3600
    plan = try relaunched(plan, at: restored)
    let taken = plan.takeConnection(id, verified: id, at: restored)
    #expect(taken)
    let join = plan.tripSignal(verified: id, running: true, at: restored)
    #expect(join == .join && plan.phase == .checking)
    let temp = Reading(42, at: restored)
    for rpm in [nil, Reading(0, at: restored), Reading(900, at: restored - 90)] {
        #expect(AutonomousStartProbePolicy.classify(coolant: temp, rpm: rpm, at: restored) != .running)
    }
    #expect(AutonomousStartProbePolicy.classify(coolant: temp, rpm: Reading(900, at: restored), at: restored) == .running)
}

@Test func suspendedDriveIsNotAReusableLiveConnectionHoursLater() {
    let id = UUID()
    var plan = AdapterStandby(adapter: id)
    plan.manualStart()
    plan.engineObserved()
    let recent = plan.tripSignal(verified: id, running: true, at: parkedAt, silence: 12)
    #expect(recent == .join && plan.phase == .driving)
    let departure = parkedAt + 28_800
    let stale = plan.tripSignal(verified: id, running: true, at: departure, silence: 28_800)
    #expect(stale == .replaceStalled && plan.phase == .waiting)
    #expect(!plan.hasSpare && !plan.recoveringDrive)
    let adopted = plan.takeConnection(id, verified: id, at: departure)
    #expect(adopted && plan.phase == .checking)
    plan.release(at: departure, linkLost: false)
    #expect(plan.phase == .held)
}
