import Foundation
import Testing
@testable import CarGaugeCore

private func sampleFrame(_ second: Double, rpm: Double?) -> TripFrame {
    let date = Date(timeIntervalSince1970: 1_800_000_000 + second)
    let coolant = DriveReading(signal: .coolant, value: 92, bytes: [132], timestamp: date, monotonic: second)
    return TripFrame(timestamp: date, monotonic: second, readings: [coolant], rpm: rpm, speed: nil, fuel: nil)
}

@Test func noTripOnCoolantAloneAndNoTemperatureHoleOnMissingRPM() async throws {
    let owner = UUID()
    let tmp = FileManager.default.temporaryDirectory.appending(path: owner.uuidString)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let archive = TelemetryArchive(url: tmp.appending(path: "history.sqlite"))
    let unknown = try await archive.record(owner: owner, frame: sampleFrame(0, rpm: nil))
    #expect(unknown == nil)
    #expect(try await archive.recentTrips().isEmpty)
    let id = try #require(try await archive.record(owner: owner, frame: sampleFrame(1, rpm: 850)))
    for (time, rpm) in [(2.0, nil), (3, 840.0), (12, 900.0)] {
        try await archive.record(owner: owner, frame: sampleFrame(time, rpm: rpm))
    }
    let plot = try await archive.plot(tripID: id, channels: [.coolant])
    let points = try #require(plot.series[.coolant])
    #expect(points.count == 4)
    #expect(Set(points.dropLast().map(\.segment)).count == 1)
    #expect(points.last?.segment != points.first?.segment)
    #expect(try await archive.recentTrips().first?.observedEngineSeconds == 0)
}


@Test func standbyRestoresOnceAndWaitsForProofOfRunningBeforeRearming() throws {
    let adapter = UUID()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var plan = AdapterStandby(adapter: adapter)
    #expect(plan.takeConnection(UUID(), verified: adapter, at: now) == false)
    #expect(plan.takeConnection(adapter, verified: UUID(), at: now) == false)
    #expect(plan.takeConnection(adapter, verified: adapter, at: now) == true)
    #expect(plan.takeConnection(adapter, verified: adapter, at: now) == false)
    #expect(plan.phase == .checking)
    plan.engineObserved()
    #expect(plan.phase == .driving)
    plan.release(at: now, linkLost: false)
    #expect(plan.delay(at: now) == 2100)
    let encoded = try JSONEncoder().encode(plan)
    var restored = try JSONDecoder().decode(AdapterStandby.self, from: encoded)
    restored.restore(at: now + 60)
    #expect(restored.takeConnection(adapter, verified: adapter, at: now + 60) == false)
    #expect(restored.takeConnection(adapter, verified: adapter, at: now + 2100) == true)
    restored.release(at: now + 2146, linkLost: false)
    #expect(restored.phase == .held)
    for _ in 0..<10 {
        restored.restore(at: now + 5000)
        #expect(restored.takeConnection(adapter, verified: adapter, at: now + 5000) == false)
    }
    restored.manualStart()
    restored.engineObserved()
    restored.release(at: now + 5001, linkLost: true)
    #expect(restored.delay(at: now + 5001) == 15)
    #expect(restored.takeConnection(adapter, verified: adapter, at: now + 5016) == true)
    restored.engineObserved()
    restored.manualStop()
    restored.restore(at: now + 6000)
    restored.release(at: now + 6001, linkLost: true)
    #expect(restored.phase == .paused)
    #expect(restored.takeConnection(adapter, verified: adapter, at: now + 9000) == false)
}

@Test func interruptedCheckAndMissingRPMDoNotPowerAdapterForever() {
    var plan = AdapterStandby(adapter: UUID())
    let now = Date()
    plan.manualStart()
    plan.restore(at: now)
    #expect(plan.phase == .waiting)
    let adapter = plan.adapter
    #expect(plan.takeConnection(adapter, verified: adapter, at: now + 2100) == true)
    plan.restore(at: now + 2110)
    #expect(plan.phase == .held)
    var window = EngineEvidenceWindow(start: 0)
    for tick in stride(from: 0.0, through: 7200, by: 2) {
        window.observe(.running, now: tick)
        #expect(!window.expired(at: tick))
    }
    #expect(window.expired(at: 7259.9) == false)
    #expect(window.expired(at: 7260) == true)
    window.disconnected(at: 7201)
    window.disconnected(at: 7225)
    window.disconnected(at: 7245)
    #expect(window.lostWhileRunning)
    window.observe(.stopped, now: 7261)
    window.disconnected(at: 7262)
    #expect(!window.lostWhileRunning && window.lastWasZero)
}

@MainActor private final class TimedVgate: OBDTransport {
    var tick = 0.0
    var rpmReply = "410C0D48"
    var voltageDelay = 0.1
    var commandDelay: [String: Double] = [:]
    var commands: [String] = []
    func connect() async throws {}
    func disconnect() {}
    func exchange(_ command: String, timeout: TimeInterval) async throws -> String {
        commands.append(command)
        tick += commandDelay[command] ?? (command == "ATRV" ? voltageDelay : 0.2)
        switch command {
        case "0105": return "410584"
        case "010C": return rpmReply
        case "0142": return "NO DATA"
        case "ATRV": return "14.1V"
        case "ATZ": return "ELM327 v2.3"
        default: return "OK"
        }
    }
}

@MainActor @Test func firstRPMDoesNotWaitForVoltageAndLateBLEIsNotFresh() async throws {
    let link = TimedVgate()
    let client = ELM327Client(transport: link, tick: { link.tick })
    try await client.initialize()
    let coolant = try await client.readCoolant()
    let before = link.tick
    var received = false
    link.voltageDelay = 7
    do {
        _ = try await client.readSupplementary(source: .vehicle, coolant: coolant) { rpm in
            #expect(rpm?.value == 850)
            #expect(link.commands.last == "010C")
            #expect(abs(link.tick - before - 0.2) < 0.0001)
            received = true
        }
        Issue.record("A completion after suspension must not enter the current snapshot")
    } catch let error as SupplementaryTimeout {
        #expect(error == .adapterVoltage)
    }
    #expect(received)
    #expect(client.latestDriveReadings[.adapterVoltage] == nil)
    #expect(client.latestDriveReadings[.rpm]?.value == 850)
    var budget = SupplementaryRecovery()
    budget.record(.adapterVoltage, at: 20)
    budget.record(.rpm, at: 20)
    budget.retryDue(at: 23)
    #expect(budget.skippedSensors == [.voltage])
    budget.retryDue(at: 25)
    #expect(budget.skippedSensors.isEmpty)
}

@MainActor @Test func fallbackDefersToCoolantAndMissingRPMIsRetried() async throws {
    let link = TimedVgate()
    let client = ELM327Client(transport: link, tick: { link.tick })
    link.rpmReply = "NO DATA"
    let coolant = Reading(92, at: .now)
    let snapshot = try await client.readSupplementary(source: .vehicle, coolant: coolant, nextCoolantAt: 0.3)
    #expect(link.commands == ["010C", "0142"])
    #expect(snapshot.voltage == nil && snapshot.rpm == nil)
    link.tick = 2.21
    link.rpmReply = "410C0D48"
    let recovered = try await client.readSupplementary(source: .vehicle, coolant: coolant)
    #expect(recovered.rpm?.value == 850)
    #expect(recovered.voltage?.value == 14.1 && recovered.voltageSource == .adapter)
    #expect(link.commands == ["010C", "0142", "010C", "ATRV"])
}

@Test func temperatureOnlyCardExpiresAndNeverCarriesChartOrFuelPayload() {
    let now = Date()
    var buffer = CarPlayActivityBuffer()
    for i in 0...12 { buffer.recordTemperature(Reading(111, at: now - Double(12-i)), level: .warning) }
    let fresh = buffer.state(at: now, temperatureOnly: true)
    #expect(fresh.coolant == 111 && fresh.level == .warning)
    #expect(fresh.temperaturePoints.isEmpty && fresh.fuelPoints.isEmpty && fresh.fuel == nil)
    let stale = buffer.state(at: now + 20, temperatureOnly: true)
    #expect(stale.coolant == nil && stale.level == .normal)
}

@Test func explicitMissingCoolantBreaksOnlyRealHistoryEvenOnAShortGap() async throws {
    let owner = UUID()
    let tmp = FileManager.default.temporaryDirectory.appending(path: owner.uuidString)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let archive = TelemetryArchive(url: tmp.appending(path: "history.sqlite"))
    let id = try #require(try await archive.record(owner: owner, frame: sampleFrame(1, rpm: 850)))
    let time = Date(timeIntervalSince1970: 1_800_000_002)
    let missing = DriveReading(signal: .coolant, value: nil, bytes: [], timestamp: time,
                               monotonic: 2, quality: .noData)
    let gap = TripFrame(timestamp: time, monotonic: 2, readings: [missing], rpm: nil, speed: nil, fuel: nil)
    try await archive.record(owner: owner, frame: gap)
    try await archive.record(owner: owner, frame: sampleFrame(3, rpm: 850))
    let plot = try await archive.plot(tripID: id, channels: [.coolant])
    let points = try #require(plot.series[.coolant])
    #expect(points.count == 2 && points[0].segment != points[1].segment)
    #expect(try await archive.recentTrips().first?.observedEngineSeconds == 0)
}

@Test func exportSeparatesSchedulingAndSensorGapsFromStopAndRenderSubmission() async throws {
    let owner = UUID()
    let tmp = FileManager.default.temporaryDirectory.appending(path: owner.uuidString)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let log = CarPlayDiagnosticJournal(directory: tmp, appVersion: "0.9.2+19", osVersion: "26.5")
    let t = Date(timeIntervalSince1970: 1_800_000_000)
    await log.record(.bleWaiting, session: owner, at: t)
    await log.record(.pidFirstValue, session: owner, at: t + 3, command: "010C", code: 2350)
    await log.record(.pidFirstValue, session: owner, at: t + 4, command: "ATRV", code: 3680)
    await log.record(.executionGap, session: owner, at: t + 15, code: 8000)
    await log.record(.pidStale, session: owner, at: t + 16, command: "0105", reason: .stale)
    await log.record(.activityPublished, session: owner, at: t + 17, publication: 3)
    await log.record(.pollStopped, session: owner, at: t + 20, reason: .manual)
    let fresh = CarPlayDiagnosticJournal(directory: tmp, appVersion: "0.9.2+19", osVersion: "26.5")
    let events = try await fresh.report(from: t, through: t + 20).events
    #expect(events.map(\.kind) == [.bleWaiting, .pidFirstValue, .pidFirstValue, .executionGap, .pidStale,
                                  .activityPublished, .pollStopped])
    #expect(events.compactMap(\.code) == [2350, 3680, 8000])
    #expect(events.compactMap(\.command) == ["010C", "ATRV", "0105"])
    #expect(events.last?.reason == .manual)
}

@Test func interruptedDriveKeepsOneRecoveryAfterDelayedTransportFailure() {
    var window = EngineEvidenceWindow(start: 0)
    window.observe(.running, now: 3)
    // A suspended task may deliver the disconnect well after 15 seconds.
    window.disconnected(at: 24)
    #expect(window.lostWhileRunning)
    let id = UUID()
    var plan = AdapterStandby(adapter: id)
    plan.manualStart()
    plan.engineObserved()
    let now = Date()
    plan.release(at: now, linkLost: window.lostWhileRunning)
    #expect(plan.delay(at: now) == AdapterStandby.lostLinkDelay)
    #expect(plan.takeConnection(id, verified: id, at: now + 15) == true)
    // Failure before observing the engine again cannot renew the short wait.
    plan.release(at: now + 18, linkLost: true)
    #expect(!plan.recoveringDrive && plan.delay(at: now + 18) == AdapterStandby.sleepAllowance)
}

@Test func retryCannotExtendCardGraceOrTreatMissingRPMAsRunning() {
    var evidence = EngineEvidenceWindow(start: 0)
    evidence.disconnected(at: 2)
    #expect(evidence.recoveryRemaining(at: 3) == 0)
    evidence.observe(.running, now: 10)
    evidence.disconnected(at: 12)
    #expect(evidence.recoveryRemaining(at: 13) == 57)
    evidence.observe(.insufficient, now: 40)
    evidence.disconnected(at: 50)
    #expect(evidence.recoveryRemaining(at: 51) == 19)
    #expect(evidence.recoveryRemaining(at: 70) == 0)
    evidence.observe(.running, now: 80)
    evidence.observe(.stopped, now: 81)
    evidence.disconnected(at: 82)
    #expect(evidence.recoveryRemaining(at: 82) == 0)
    evidence.observe(.running, now: 83)
    evidence.disconnected(at: 143)
    #expect(!evidence.lostWhileRunning)
}

@MainActor @Test func lateAdapterReplyAfterSuspensionDoesNotBecomeFreshTelemetry() async throws {
    for delay in [2.8, 3.2, 20, 120] {
        let wire = TimedVgate()
        let client = ELM327Client(transport: wire, tick: { wire.tick })
        wire.commandDelay["0105"] = delay
        if delay < 3 {
            let reading = try await client.readCoolant()
            #expect(reading.value == 92)
        } else {
            do {
                _ = try await client.readCoolant()
                Issue.record("Accepted a response beyond the original 0105 deadline")
            } catch let error as OBDError {
                #expect(error == .timeout)
            }
            #expect(client.latestDriveReadings[.coolant] == nil)
        }
    }
    let wire = TimedVgate()
    wire.commandDelay["ATZ"] = 6
    let client = ELM327Client(transport: wire, tick: { wire.tick })
    do {
        try await client.initialize()
        Issue.record("Continued initialization after a late ATZ")
    } catch let error as OBDError {
        #expect(error == .timeout)
    }
    #expect(wire.commands == ["ATZ"])
}
