import Foundation
import Testing
@testable import CarGaugeCore

@Test(arguments: [1, 2, 3], [300, 3000])
func requiredChannelsProgressWithinFiniteWireBudget(slots: Int, cycles: Int) {
    var plan = VehiclePollPlan()
    for page in OBDSupportPage.allCases {
        plan.record(page: page, bits: VehiclePollPlan.referenceMasks[page.base]!)
    }
    let required: Set<DriveSignal> = [.speed, .map, .fuelStatus, .intake, .commandedLambda, .runTime]
    var first: [DriveSignal: Int] = [:]
    var last: [DriveSignal: Int] = [:]
    var worst: [DriveSignal: Int] = [:]
    for tick in 0..<cycles {
        let turn = plan.next(at: Double(tick) * 1.4, background: true, timeBudget: Double(slots) * 0.20 + 0.001)
        #expect(turn.count <= slots)
        for signal in turn {
            first[signal] = first[signal] ?? tick
            worst[signal] = max(worst[signal] ?? 0, tick - (last[signal] ?? tick))
            last[signal] = tick
        }
    }
    #expect(Set(first.keys) == required)
    for signal in required {
        #expect((first[signal] ?? cycles) < 24)
        #expect((worst[signal] ?? cycles) < 24)
        #expect(cycles - (last[signal] ?? 0) < 24)
    }
}

@Test func exhaustedDiscoveryCanResumeOnNewLinkAfterCooldown() {
    var discovery = VehicleSupportDiscovery()
    for time in [0.0, 3.0, 9.0] { discovery.failed(.pids01To20, at: time) }
    #expect(discovery.due(at: 60) == nil)
    discovery.resetLink()
    #expect(discovery.due(at: 17) == nil)
    #expect(discovery.due(at: 18) == .pids01To20)
}

@Test func onlyUsableRepliesRefreshARequiredChannel() {
    var plan = VehiclePollPlan()
    plan.record(page: .pids01To20, bits: VehiclePollPlan.referenceMasks[0]!)
    _ = plan.next(at: 0, background: true, timeBudget: 0)
    plan.started(.map, at: 0)
    plan.completed(.map, at: 0.25, received: true)
    plan.refreshFreshness(at: 2, background: true)
    #expect(!plan.overdue.contains(.map))
    plan.started(.map, at: 2.5)
    plan.completed(.map, at: 2.6, received: false)
    plan.refreshFreshness(at: 2.6, background: true)
    #expect(plan.overdue.contains(.map))
    _ = plan.next(at: 4, background: true, timeBudget: 0.6)
    #expect(plan.overdue.contains(.map))
    plan.started(.map, at: 4.1)
    plan.completed(.map, at: 4.2, received: true)
    plan.refreshFreshness(at: 4.2, background: true)
    #expect(!plan.overdue.contains(.map))
}

@Test func sameMasksDoNotCarryConfirmationToAnotherAdapterOrProtocol() throws {
    let masks = VehiclePollPlan.referenceMasks
    let adapter = UUID()
    func profile(adapter: UUID = adapter, protocolID: String? = "6",
                 masks: [UInt8: UInt32] = masks) -> VehicleConnectionProfile? {
        VehicleConnectionProfile(profile: .elantraHD2011G4FCManual, adapterID: adapter,
                                 protocolID: protocolID, masks: masks)
    }
    let confirmed = try #require(profile())
    #expect(confirmed == profile())
    #expect(confirmed != profile(adapter: UUID()))
    #expect(confirmed != profile(protocolID: "8"))
    #expect(profile(protocolID: nil) == nil)
    #expect(profile(masks: [0: masks[0]!]) == nil)
}
