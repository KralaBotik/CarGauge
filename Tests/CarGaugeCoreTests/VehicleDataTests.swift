import Foundation
import Testing
@testable import CarGaugeCore

@Test func vehicleRegistryDistinguishesCapabilityFromAvailability() throws {
    let ids = VehicleParameterRegistry.parameters.map(\.id)
    #expect(Set(ids).count == ids.count)
    #expect(VehicleParameterRegistry.parameters.first { $0.id == VehicleParameterRegistry.fuelLevel }?.readCommand == nil)
    let sample = DriveReading(signal: .runTime, value: 10, bytes: [0, 10], timestamp: .now, monotonic: 6)
    #expect(VehicleParameterRegistry.availability(for: .runTime, advertised: true, sample: nil, at: 6) == .advertised)
    let failure = DriveReading(signal: .runTime, value: nil, bytes: [], timestamp: .now, monotonic: 6, quality: .noData)
    #expect(VehicleParameterRegistry.availability(for: .runTime, advertised: true, sample: failure, at: 6) == .temporaryFailure)
    #expect(VehicleParameterRegistry.availability(for: .runTime, advertised: true, sample: sample, at: 7) == .confirmed)
    #expect(VehicleParameterRegistry.availability(for: .runTime, advertised: true, sample: sample, at: 20) == .stale)
}

@Test func discoveryRetriesWithBackoffAndRetainsLimitsAcrossLinkReset() {
    var discovery = VehicleSupportDiscovery()
    #expect(discovery.due(at: 0) == .pids01To20)
    discovery.failed(.pids01To20, at: 0)
    discovery.resetLink()
    #expect(discovery.due(at: 2.99) == nil)
    discovery.failed(.pids01To20, at: 3)
    #expect(discovery.due(at: 8.99) == nil)
    #expect(discovery.due(at: 9) == .pids01To20)
    discovery.completed(.pids01To20, hasMore: true)
    #expect(discovery.due(at: 9) == .pids21To40)
    for time in [9.0, 12, 18] { discovery.failed(.pids21To40, at: time) }
    #expect(discovery.due(at: 110) == nil && discovery.isDegraded)
}

@Test func deadlinesServeRuntimeAndLambdaOrReportInsufficientWireBudget() {
    for cycleTime in [1.4, 2.25, 2.65] {
        var plan = VehiclePollPlan()
        for page in OBDSupportPage.allCases { plan.record(page: page, bits: VehiclePollPlan.referenceMasks[page.base] ?? 0) }
        var counts: [DriveSignal: Int] = [:]
        for step in 0..<Int(600 / cycleTime) {
            let order = plan.next(at: Double(step) * cycleTime, background: false)
            #expect(order.count <= 3)
            for signal in order {
                counts[signal, default: 0] += 1
                plan.observedCost(0.32, for: signal)
            }
        }
        #expect((counts[.runTime] ?? 0) > 10)
        #expect((counts[.commandedLambda] ?? 0) > 10)
        #expect(plan.next(at: 1000, background: true, timeBudget: 0.01).isEmpty)
        #expect(plan.overdue.contains(.runTime))
        #expect(plan.deferredByBudget.contains(.commandedLambda))
    }
}

@Test func immediateThermalHistoryDoesNotDependOnAStoredTripOrDisappearOnSilence() {
    var engine = MonitoringEngine()
    let timestamp = Date(timeIntervalSince1970: 150)
    let sample = DriveReading(signal: .coolant, value: 119, bytes: [159], timestamp: timestamp, monotonic: 100)
    let events = engine.observeCoolant(.init(timestamp: timestamp, monotonic: 100, readings: [.coolant: sample]))
    #expect(events.filter { $0.ruleID == "coolant.critical" && $0.kind == .problem }.count == 1)
    let next = engine.evaluate(.init(timestamp: timestamp + 6, monotonic: 106, readings: [:]))
    #expect(next.events.isEmpty)
    #expect(engine.checkpoint.openIssues.contains { $0.ruleID == "coolant.critical" })
}
