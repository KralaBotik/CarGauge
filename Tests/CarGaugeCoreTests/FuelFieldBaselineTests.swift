@testable import CarGaugeCore
import Foundation
import Testing

@Test func baseline091DropsAnOtherwiseFreshFuelValueOnAWithoutMAPCycle() throws {
    var plan = VehiclePollPlan()
    for page in OBDSupportPage.allCases {
        plan.record(page: page, bits: VehiclePollPlan.referenceMasks[page.base]!)
    }
    #expect(plan.next(at: 10, background: true).contains(.map))
    let next = plan.next(at: 11.42, background: true)
    #expect(!next.contains(.map))
    let now = 11.55
    func sample(_ signal: DriveSignal, _ value: Double, _ time: Double, bytes: [UInt8] = []) -> DriveReading {
        .init(signal: signal, value: value, bytes: bytes, timestamp: Date(timeIntervalSince1970: time), monotonic: time)
    }
    let reads: [DriveSignal: DriveReading] = [
        .map: sample(.map, 41, 10.25), .rpm: sample(.rpm, 1800, 11.42), .intake: sample(.intake, 30, 9.1),
        .fuelStatus: sample(.fuelStatus, 2, 10, bytes: [2, 0])
    ]
    let valid = try #require(SpeedDensity.estimate(readings: reads, at: now, targetProfile: plan.isTargetProfile))
    let previousCapture = next.contains(.map) ? valid : nil
    #expect(previousCapture == nil)
}

@Test func baseline091AllowsFuelStatusToAgeOutWithOptionalPolling() {
    var plan = VehiclePollPlan()
    for page in OBDSupportPage.allCases {
        plan.record(page: page, bits: VehiclePollPlan.referenceMasks[page.base]!)
    }
    var t = 0.0
    var lastClosed = 0.0
    var reasons = 0
    for cycle in 0..<300 {
        let background = cycle >= 150
        if plan.next(at: t, background: background).contains(.fuelStatus) { lastClosed = t }
        if cycle >= 5 && t - lastClosed >= 5 { reasons += 1 }
        t += (background ? 2 : 1) + [0.23, 0.78, 0.37, 0.61, 0.18][cycle % 5]
    }
    print("0.9.1 unexpectedly stale closed-loop frames: \(reasons)/300")
    #expect(reasons > 0)
}
