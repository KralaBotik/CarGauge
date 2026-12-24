import CarGaugeCore
import Foundation

// Deterministic virtual wire, no hardware or wall clock sleeps. Compile this
// same driver against the actual Swift module of each revision.
@main struct Replay {
    static func main() async throws {
        for ms in [70, 160, 240, 310, 410] {
            try await run(ms, connect: 49)
        }
        try await run(160, connect: 35)
        try await run(160, connect: 57, faults: true)
    }

    static func run(_ ms: Int, connect: Int, faults: Bool = false) async throws {
        let owner = UUID()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(owner.uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = TelemetryArchive(url: folder.appendingPathComponent("trace.sqlite"))
        let epoch = Date(timeIntervalSince1970: 1_798_000_000)
        var budget = DrivePollBudget()
        var plan = VehiclePollPlan()
        var discovery = VehicleSupportDiscovery()
        var gate = FuelObservationGate()
        var engine = EngineStartTracker()
        var current = [DriveSignal:DriveReading]()
        var lastVoltage: Double?
        var tick = 0.0
        var cycle = 0
        var temperatures: [Double] = []
        var extra = 0
        var liveFrames = ""
        var attempts: [String:Int] = [:]
        #if PASSPORT_BACKGROUND
        var tail = PassportPollWindow()
        #endif
        while tick < 1806 {
            let start = tick
            let deadline = start + budget.period(background: true)
            let stopped = start >= 1800
            let section = Int(start) % 300
            let parked = start < 300 || section < 67 || section >= 278 || stopped
            let city = section < 168
            let phase = Double(section) / 8
            let speed = parked ? 0 : (city ? 35 : 62) + Int(7 * sin(phase))
            let rpm = stopped ? 0 : parked ? 825 + Int(15 * sin(phase)) : (city ? 2150 : 2420) + Int(230 * sin(phase))
            let coolant = min(88 + Int(2 * sin(phase/4)), connect + Int(start/7))
            let coast = !parked && section > 261
            let closed = start > 20 && !coast
            var batch: [DriveReading] = []
            func receive(_ s: DriveSignal) throws -> DriveReading {
                // Vary cost by channel and cycle. Dropping an optional channel
                // cannot change the cost sequence of mandatory measurements.
                let seed = (cycle * 37 + Int(s.rawValue) * 13) % 41
                let factor = 0.86 + Double(seed)*0.007 + (cycle % 41 == 11 ? 0.19 : 0)
                tick += Double(ms) / 1000 * factor
                attempts[s.command,default:0] += 1
                let date = epoch + tick
                if faults && (s == .oxygen1 || (s == .load && (500...620).contains(start))) {
                    return DriveReading(signal:s, value:nil, bytes:[], timestamp:date, monotonic:tick, quality:.noData)
                }
                let value: Int
                switch s {
                case .rpm: value = rpm*4
                case .coolant: value = coolant+40
                case .speed: value = speed
                case .map: value = (parked ? 32 : coast ? 21 : 52) + Int(3*sin(phase))
                case .intake: value = 54 + Int(sin(phase))
                case .ambient: value = 28
                case .fuelStatus: value = (closed ? 2 : 4) * 256
                case .commandedLambda: value = 32768
                case .runTime: value = 360 + Int(tick)
                case .shortTrim: value = 128 + Int(5 * sin(phase))
                case .longTrim: value = 131
                case .load: value = (parked ? 46 : 95) + Int(6 * sin(phase))
                case .oxygen1, .oxygen2: value = ((s == .oxygen1 ? 90 : 123) + Int(48 * sin(phase))) * 256 + 128
                case .adapterVoltage:
                    return DriveReading(signal:s, value:14.2, bytes:Array("14.2V".utf8), timestamp:date, monotonic:tick)
                default: fatalError("unexpected command \(s)")
                }
                let word = [DriveSignal.rpm,.commandedLambda,.fuelStatus,.runTime,.oxygen1,.oxygen2].contains(s)
                let raw = String(format:word ? "41%02X%04X" : "41%02X%02X",Int(s.rawValue),value)
                return try DriveReading.decode(s,response:raw,timestamp:date,monotonic:tick)
            }
            batch.append(try receive(.coolant))
            temperatures.append(tick)
            let voltage = budget.needsVoltage(at: tick,lastResponse:lastVoltage)
            let revs = try receive(.rpm)
            batch.append(revs)
            if voltage && tick < deadline {
                if lastVoltage == nil { tick += Double(ms) / 1000 } // 0142 unavailable
                if tick < deadline {
                    batch.append(try receive(.adapterVoltage))
                    lastVoltage = tick
                }
            }
            budget.observePrimary(tick-start)
            let limit = budget.extrasDeadline(nextCoolantAt:deadline, rpm:revs)
            if !stopped, let page = discovery.due(at:tick), budget.canProbe(at:tick,until:limit) {
                let elapsed = Double(ms)/1000
                tick += elapsed
                budget.observeSupport(elapsed)
                let mask = VehiclePollPlan.referenceMasks[UInt8(page.rawValue.suffix(2),radix:16)!]!
                plan.record(page:page,bits:mask)
                discovery.completed(page,hasMore:mask & 1 != 0)
            }
            let turn = stopped ? [] : plan.next(at:tick,background:true,timeBudget:max(0,limit-tick))
            for s in turn {
                if plan.expectedCost(for:s) > limit-tick { plan.deferPlanned(s); continue }
                let sent = tick
                plan.started(s,at:sent)
                let answer = try receive(s)
                plan.observedCost(tick-sent,for:s)
                plan.completed(s,at:tick,received:answer.quality == .received)
                budget.observeSecondary(tick-sent)
                batch.append(answer)
            }
            for item in batch { current[item.signal] = item }
            let reset = engine.update(runtime:batch.first{$0.signal == .runTime},rpm:revs,at:tick)
            if reset || rpm == 0 { gate.engineBoundary(at:tick) }
            #if PASSPORT_BACKGROUND
            if let sample = tail.take(at:tick, inputs:current, frame:batch, reset:reset) {
                batch.append(sample)
                current[sample.signal] = sample
            }
            #endif
            let fuel = gate.update(current,now:tick,profile:plan.isTargetProfile,
                                   lambdaRequired:plan.supports(.commandedLambda),calibration:1)
            let velocity = batch.first { $0.signal == .speed && $0.isFresh(at:tick,within:3) }
            let frame = TripFrame(timestamp:epoch+tick,monotonic:tick,readings:batch,rpm:revs.value,
                                  speed:velocity?.value,fuel:batch.contains{$0.signal == .map} ? fuel : nil,
                                  estimatedEngineStart:engine.estimate,connectedAt:epoch)
            try await archive.record(owner:owner,frame:frame)
            let core = batch.filter { ![DriveSignal.load,.shortTrim,.longTrim,.oxygen1,.oxygen2].contains($0.signal) }
            let wire = core.map { "\($0.signal.command)@\($0.monotonic)" }.sorted().joined(separator:" ")
            let rate = frame.fuel.map { String($0.litresPerHour) } ?? "NA"
            liveFrames += "\(wire);\(tick);\(rate)\n"
            #if PASSPORT_BACKGROUND
            if let s = tail.next(at:tick,until:limit,plan:plan,budget:budget,inputs:current) {
                let sent = tick
                let reading = try receive(s)
                tail.finish(reading,started:sent,until:limit)
                extra += 1
            }
            #endif
            tick = max(tick,deadline)
            if faults && cycle == 384 { tick += 16 }
            cycle += 1
        }
        let report = try await archive.passportReport(now:epoch+tick+1)
        let trips = try await archive.recentTrips()
        guard let trip = trips.first, trip.finishReason == "engine_stopped", report.excludedTrips == 0 else {
            fatalError("Unexpected trip \(trips.count), finish \(trips.first?.finishReason ?? "nil")")
        }
        let gaps = zip(temperatures.dropFirst(),temperatures).map(-).sorted()
        let counts = PassportMetric.allCases.map { metric in
            report.series.filter{$0.metric == metric}.flatMap(\.points).filter{!$0.excluded}.reduce(0){$0+$1.count}
        }
        if let folder = ProcessInfo.processInfo.environment["TRACE_DIRECTORY"] {
            let url = URL(fileURLWithPath:folder).appendingPathComponent("\(ms)-\(connect).txt")
            try liveFrames.write(to:url, atomically:true, encoding:.utf8)
        }
        let fields = [ms,connect,cycle,extra] + counts
        print(fields.map(String.init).joined(separator:","), String(format:"%.3f,%.3f,%.3f,%.3f",
              gaps[gaps.count*95/100],gaps.last!,trip.fuelSeconds,trip.distanceSeconds),
              trip.litres.map { String(format:"%.5f",$0) } ?? "NA",
              attempts.keys.sorted().map{ "\($0)=\(attempts[$0]!)" }.joined(separator:" "),separator:",")
    }
}
