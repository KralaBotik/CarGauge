import Foundation
import Testing
@testable import CarGaugeCore

@Test func twoPhysicalSlotsServeRunningTimeAndRequiredFuelInputs() {
    var plan = VehiclePollPlan()
    for page in OBDSupportPage.allCases {
        plan.record(page: page, bits: VehiclePollPlan.referenceMasks[page.base]!)
    }
    var requested: Set<DriveSignal> = []
    for tick in 0..<300 {
        let turn = plan.next(at: Double(tick) * 1.4, background: false)
        requested.formUnion(turn.prefix(2))
        for signal in turn.dropFirst(2) { plan.deferPlanned(signal) }
    }
    #expect(requested.isSuperset(of: [.speed, .map, .fuelStatus, .intake, .commandedLambda, .runTime]))
}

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
        let time = Double(tick) * 1.4
        let turn = plan.next(at: time, background: true, timeBudget: Double(slots) * 0.20 + 0.001)
        #expect(turn.count <= slots)
        for (index, signal) in turn.enumerated() {
            plan.started(signal, at: time + Double(index) * 0.20)
            plan.completed(signal, at: time + Double(index + 1) * 0.20, received: true)
            first[signal] = first[signal] ?? tick
            worst[signal] = max(worst[signal] ?? 0, tick - (last[signal] ?? tick))
            last[signal] = tick
        }
    }
    #expect(Set(first.keys) == required.union([.ambient]))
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

@Test func skippedCommandsDoNotConsumeAnAttemptOrExtendFreshness() throws {
    var plan = VehiclePollPlan()
    #expect(plan.next(at: 0, background: true).isEmpty)
    plan.record(page: .pids01To20, bits: VehiclePollPlan.referenceMasks[0]!)
    let original = try #require(plan.next(at: 0, background: true, timeBudget: 0.21).first)
    plan.deferPlanned(original)
    #expect(plan.next(at: 0.01, background: true, timeBudget: 0.21) == [original])
    plan.started(original, at: 0.04)
    plan.observedCost(0.39, for: original)
    plan.completed(original, at: 0.43, received: false)
    #expect(!plan.next(at: 2, background: true, timeBudget: 0.3).contains(original))
    #expect(plan.overdue.contains(original))
    #expect(plan.deferredByBudget.contains(original))
    let permitted = plan.next(at: 4, background: true, excluding: [original])
    #expect(!permitted.contains(original))
    #expect(plan.overdue.contains(original))
    #expect(!permitted.contains(.commandedLambda)) // no 0140 response in this link
}

@Test(arguments: [false, true])
func variableELMDelayPreservesPrimaryHeadroomAndSecondaryProgress(background: Bool) {
    var budget = DrivePollBudget()
    var plan = VehiclePollPlan()
    for page in OBDSupportPage.allCases {
        plan.record(page: page, bits: VehiclePollPlan.referenceMasks[page.base]!)
    }
    var now = 0.0
    var lastVoltage: Double?
    var previousRPM: Double?
    var previousCoolant: Double?
    var count: [DriveSignal: Int] = [:]
    for tick in 0..<300 {
        let began = now
        let period = budget.period(background: background)
        let cost = tick < 100 ? 0.18 : (tick < 200 ? 0.45 : 0.24)
        now += cost
        if let previousCoolant { #expect(now - previousCoolant < DriveSignal.coolant.pollDeadline) }
        previousCoolant = now
        let readVoltage = budget.needsVoltage(at: now, lastResponse: lastVoltage)
        now += cost
        let rpm = DriveReading(signal: .rpm, value: 850, bytes: [], timestamp: .now, monotonic: now)
        if let previousRPM { #expect(now - previousRPM < DriveSignal.rpm.pollDeadline) }
        previousRPM = now
        if readVoltage {
            now += cost
            if let lastVoltage { #expect(now - lastVoltage < 5) }
            lastVoltage = now
        }
        budget.observePrimary(now - began)
        let deadline = budget.extrasDeadline(nextCoolantAt: began + period, rpm: rpm)
        let turn = plan.next(at: now, background: background, timeBudget: max(0, deadline - now))
        for signal in turn {
            guard now + plan.expectedCost(for: signal) <= deadline else {
                plan.deferPlanned(signal)
                continue
            }
            plan.started(signal, at: now)
            // Deterministic latency variation, with a slower secondary sensor.
            let elapsed = cost + (signal == .intake ? 0.08 : 0.01 * Double(tick % 5))
            now += elapsed
            budget.observeSecondary(elapsed)
            plan.observedCost(elapsed, for: signal)
            plan.completed(signal, at: now, received: signal != .oxygen1)
            count[signal, default: 0] += 1
        }
        #expect(rpm.isFresh(at: now, within: DriveSignal.rpm.pollDeadline))
        now = max(now, began + period)
    }
    for signal: DriveSignal in [.speed, .map, .fuelStatus, .intake, .commandedLambda, .runTime] {
        #expect((count[signal] ?? 0) > 10)
    }
}

@Test func slowWireDoesNotAuthorizeStaleRPMOrSecondaryWorkPastDeadline() {
    var budget = DrivePollBudget()
    let rpm = DriveReading(signal: .rpm, value: 800, bytes: [], timestamp: .now, monotonic: 10)
    let deadline = budget.extrasDeadline(nextCoolantAt: 14, rpm: rpm)
    #expect(deadline < 13)
    #expect(!budget.canProbe(at: 12.85, until: deadline))
    #expect(!rpm.isFresh(at: 13.01, within: DriveSignal.rpm.pollDeadline))
    budget.observeDiagnostic(1.05)
    #expect(!budget.canDiagnose(at: 10, until: 10.25))
    #expect(budget.canDiagnose(at: 10, until: 11.1))
}

@Test func stalledWriterHasBoundedBacklogAndKeepsStopAfterLastGoodFrame() throws {
    let owner = UUID()
    var queue = DriveHistoryQueue()
    func sample(_ tick: Int) -> DriveHistoryQueue.Write {
        let frame = TripFrame(timestamp: Date(timeIntervalSince1970: Double(tick)), monotonic: Double(tick),
                              readings: [], rpm: 850, speed: 0, fuel: nil)
        return .frame(owner, frame, nil)
    }
    for tick in 0..<500 {
        let accepted = queue.append(sample(tick))
        #expect(accepted == (tick < 32))
    }
    let stopped = queue.append(.boundary(owner, "manual", false))
    #expect(stopped)
    for tick in 0..<32 {
        guard case .frame(let id, let frame, _) = queue.pop() else {
            Issue.record("Lost an accepted frame before the lifecycle boundary")
            return
        }
        #expect(id == owner)
        #expect(frame.monotonic == Double(tick))
    }
    guard case .boundary(let id, let reason, let resumable) = queue.pop() else {
        Issue.record("Missing storage-interruption marker")
        return
    }
    #expect(id == owner)
    #expect(reason == "storage_interrupted")
    #expect(!resumable)
    #expect(queue.pop() == nil)
}

@Test func interruptedTurnCannotReuseRPMFromAnEarlierCoolantRequest() {
    func sample(_ signal: DriveSignal, _ time: Double) -> DriveReading {
        .init(signal: signal, value: signal == .rpm ? 850 : 92, bytes: [], timestamp: .now, monotonic: time)
    }
    let previous = sample(.rpm, 9.9)
    let temperature = sample(.coolant, 10)
    let new = sample(.rpm, 10.1)
    #expect(!previous.isCurrentRPM(after: temperature, at: 10.25))
    #expect(new.isCurrentRPM(after: temperature, at: 12.99))
    #expect(!new.isCurrentRPM(after: temperature, at: 13.11))
    #expect(DriveSignal.rpm.displayLifetime == 3)
    #expect(DriveSignal.coolant.displayLifetime == 5)
    #expect(DriveSignal.adapterVoltage.displayLifetime == 5)
}

@Test func diagnosticsGetABoundedTurnWithoutDelayingPrimaryReadings() {
    var budget = DrivePollBudget()
    let original = budget.diagnosticReserve
    for _ in 0..<20 { budget.observeDiagnostic(0.0001) }
    #expect(budget.diagnosticReserve == original)
    for tick in 1...12 {
        let deadline = budget.secondaryDeadline(at: 0.4, until: 1.1, diagnosticPending: true)
        if tick.isMultiple(of: 6) {
            #expect(budget.canDiagnose(at: deadline, until: 1.1))
            #expect(deadline > 0.8)
        } else {
            #expect(deadline == 1.1)
        }
    }
    for _ in 0..<12 {
        let late = budget.secondaryDeadline(at: 1.0, until: 1.1, diagnosticPending: true)
        #expect(late == 1.1)
        #expect(!budget.canDiagnose(at: 1.0, until: late))
    }
}
