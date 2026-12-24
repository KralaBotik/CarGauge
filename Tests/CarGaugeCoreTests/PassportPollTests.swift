import Foundation
import Testing
@testable import CarGaugeCore

private let fullPlan: VehiclePollPlan = {
    var p = VehiclePollPlan()
    for page in OBDSupportPage.allCases { p.record(page:page,bits:VehiclePollPlan.referenceMasks[page.base]!) }
    return p
}()

private func measurement(_ signal: DriveSignal, _ value: Double, _ time: Double) -> DriveReading {
    .init(signal:signal,value:value,bytes: signal == .fuelStatus ? [UInt8(value),0] : [],
          timestamp:Date(timeIntervalSince1970:time),monotonic:time)
}
private func snapshot(_ t: Double, rpm: Double = 810, speed: Double = 0, temp: Double = 88,
                      status: Double = 2) -> [DriveSignal:DriveReading] {
    [.coolant: measurement(.coolant,temp,t), .rpm: measurement(.rpm,rpm,t),
     .speed: measurement(.speed,speed,t), .fuelStatus: measurement(.fuelStatus,status,t)]
}

@Test func passportWireNeedsSpareTimeAndActualContext() {
    var window = PassportPollWindow()
    let inputs = snapshot(1)
    let budget = DrivePollBudget()
    #expect(window.next(at:1,until:2,plan:.init(),budget:budget,inputs:inputs) == nil)
    #expect(window.next(at:1,until:1.32,plan:fullPlan,budget:budget,inputs:inputs) == nil)
    for invalid in [snapshot(1,rpm:0),snapshot(1,temp:105),snapshot(1,speed:5),snapshot(-4)] {
        #expect(window.next(at:1,until:2,plan:fullPlan,budget:budget,inputs:invalid) == nil)
    }
    #expect(window.next(at:1,until:2,plan:fullPlan,budget:budget,inputs:inputs) == .load)
    #expect(window.next(at:1.1,until:2,plan:fullPlan,budget:budget,inputs:inputs) == nil)
    window.finish(measurement(.load,25,1.2),started:1,until:2)
    let next = snapshot(3)
    let batch = Array(next.values)
    var copy = window
    #expect(copy.take(at:3,inputs:next,frame:batch,reset:false)?.monotonic == 1.2)
    #expect(copy.take(at:3,inputs:next,frame:batch,reset:false) == nil)
    copy = window
    #expect(copy.take(at:3,inputs:next,frame:batch,reset:true) == nil)
    copy = window
    #expect(copy.take(at:3,inputs:snapshot(3,speed:50),frame:batch,reset:false) == nil)
    copy = window
    #expect(copy.take(at:6,inputs:snapshot(6),frame:batch,reset:false) == nil)
    copy = window
    #expect(copy.take(at:3,inputs:next,frame:batch+[measurement(.load,20,3)],reset:false) == nil)
    window.resetLink()
    #expect(window.take(at:3,inputs:next,frame:batch,reset:false) == nil)
}

@Test func passportWireBacksOffAndNeverUsesOpenLoopOxygen() {
    var window = PassportPollWindow()
    func next(_ t: Double, closed: Bool = false) -> DriveSignal? {
        window.next(at:t,until:t+1,plan:fullPlan,budget:.init(),inputs:snapshot(t,status:closed ? 2 : 4))
    }
    #expect(next(0) == .load)
    window.finish(measurement(.load,25,0.2),started:0,until:1)
    let primary = snapshot(2)
    _ = window.take(at:2,inputs:primary,frame:Array(primary.values),reset:false)
    #expect(next(2) == nil)
    #expect(next(2,closed:true) == .shortTrim)
    window.finish(measurement(.shortTrim,2,2.1),started:2,until:3)
    #expect(window.take(at:4,inputs:snapshot(4,status:4),frame:Array(primary.values),reset:false) == nil)
    #expect(next(6) == .load)
    window.interrupted(at:8)
    window.resetLink()
    #expect(next(30,closed:true) == nil)
    #expect(next(130) == nil)
    #expect(next(130,closed:true) != nil)
    window.interrupted(at:132)
    window.resetLink()
    #expect(next(2100,closed:true) == nil)
    #expect(next(15000,closed:true) != nil)
}

@Test func slowOrMissingPassportResponsesDoNotRenewAnAllowance() {
    var window = PassportPollWindow()
    func pick(_ t: Double) -> DriveSignal? {
        window.next(at:t,until:t+1,plan:fullPlan,budget:.init(),inputs:snapshot(t,temp:50))
    }
    #expect(pick(1) == .load)
    window.finish(.init(signal:.load,value:nil,bytes:[],timestamp:.now,monotonic:1.2,quality:.noData),
                  started:1,until:2)
    window.resetLink()
    #expect(pick(30) == nil)
    #expect(pick(32) == .load)
    window.finish(measurement(.load,23,33.2),started:32,until:33)
    window.resetLink()
    #expect(pick(150) == nil)
    #expect(pick(154) == .load)
}

@Test func delayedNoDataHonoursBothCooldowns() {
    var window = PassportPollWindow()
    func probe(_ t: Double) -> DriveSignal? {
        window.next(at:t,until:t+1,plan:fullPlan,budget:.init(),inputs:snapshot(t,temp:50))
    }
    #expect(probe(1) == .load)
    window.finish(.init(signal:.load,value:nil,bytes:[],timestamp:.now,monotonic:1.75,quality:.noData),
                  started:1,until:2)
    window.resetLink()
    #expect(probe(60) == nil)
    #expect(probe(122) == .load)
}
