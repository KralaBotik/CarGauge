import Foundation
import Testing
@testable import CarGaugeCore

@Test func restoredProbeTicketIsSingleUseEvenAfterProcessRestart() throws {
    let candidate = UUID()
    let other = UUID()
    let armed = AutonomousStartTicket(adapter: candidate)
    #expect(armed.consuming(for: other) == nil)
    #expect(!AutonomousStartProbePolicy.matches(armed: candidate, verified: other, observed: candidate))
    #expect(!AutonomousStartProbePolicy.matches(armed: candidate, verified: nil, observed: candidate))
    #expect(AutonomousStartProbePolicy.matches(armed: candidate, verified: candidate, observed: candidate))

    let ready = try #require(armed.consuming(for: candidate))
    let restored = try JSONDecoder().decode(AutonomousStartTicket.self, from: JSONEncoder().encode(ready))
    #expect(armed.session == restored.session)
    #expect(ready == restored && restored.isConsumed)
    #expect(restored.consuming(for: candidate) == nil)
}

@Test func probeRequiresFreshCoolantAndEngineSpeedAndTreatsZeroAsStopped() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let freshCoolant = Reading(92, at: now - 1)
    let staleCoolant = Reading(92, at: now - 60)
    let running = Reading(850, at: now)
    #expect(AutonomousStartProbePolicy.classify(coolant: freshCoolant, rpm: running, at: now) == .running)
    #expect(AutonomousStartProbePolicy.classify(coolant: freshCoolant, rpm: Reading(0, at: now), at: now) == .stopped)
    #expect(AutonomousStartProbePolicy.classify(coolant: freshCoolant, rpm: nil, at: now) == .insufficient)
    #expect(AutonomousStartProbePolicy.classify(coolant: staleCoolant, rpm: running, at: now) == .insufficient)
    #expect(AutonomousStartProbePolicy.classify(coolant: freshCoolant, rpm: Reading(850, at: now + 1), at: now) == .insufficient)
    #expect(AutonomousStartProbePolicy.classify(coolant: freshCoolant, rpm: Reading(.nan, at: now), at: now) == .insufficient)
    #expect(AutonomousStartProbePolicy.classify(coolant: Reading(216, at: now), rpm: running, at: now) == .insufficient)
}
