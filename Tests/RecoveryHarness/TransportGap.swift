import Foundation
import CoreBluetooth
import CarGaugeCore

enum AdapterWait { static let identifier = "test" }

@MainActor @main struct TransportGap {
    static func suspendExecutor(seconds: Double) { Thread.sleep(forTimeInterval: seconds) }

    static func wait(_ condition: () -> Bool) async throws {
        let until = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition(), ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(5)) }
        precondition(condition())
    }

    static func main() async throws {
        let gap = Double(CommandLine.arguments[1])!
        let id = UUID()
        let link = BLETransport(targetID: id)
        let manager = CBCentralManager(delegate: link, queue: .main)
        let device = CBPeripheral(id)
        device.state = .connected
        let rx = CBCharacteristic("2AF0", .notify)
        let tx = CBCharacteristic("2AF1", .write)
        let service = CBService("18F0", [rx, tx])
        device.services = [service]
        precondition(link.adoptConnectedPeripheral(device, central: manager))
        let connection = Task { try await link.connect() }
        try await wait { device.delegate != nil }
        link.peripheral(device, didDiscoverServices: nil)
        link.peripheral(device, didDiscoverCharacteristicsFor: service, error: nil)
        link.peripheral(device, didUpdateNotificationStateFor: rx, error: nil)
        try await connection.value

        for n in 1...2 {
            let response = Task { try await link.exchange("ATRV", timeout: 3) }
            try await wait { device.writes.count == n }
            precondition(device.writes.last == Data("ATRV\r".utf8))
            link.peripheral(device, didWriteValueFor: tx, error: nil)
            rx.value = Data("14.2V\r>".utf8)
            link.peripheral(device, didUpdateValueFor: rx, error: nil)
            if n == 1 {
                let value = try await response.value
                precondition(value.contains("14.2"))
                continue
            }
            // Both the BLE acknowledgment and the complete ELM frame arrived.
            // Prevent the queued 60 ms tail guard from running until after expiry.
            suspendExecutor(seconds: gap)
            do {
                _ = try await response.value
                fatalError("Late completion must not appear fresh")
            } catch OBDError.timeout {}
            precondition(link.isClosed && manager.cancellations == 1)
            #if !LEGACY_GAP
            precondition(link.exchangeProgress?.stage == .settlingFrame)
            let timing = link.exchangeProgress!.timing(at: DriveClock.now)
            precondition(Double(timing.quietMS) >= gap * 1000 - 1)
            print("stage=settlingFrame quietMs=\(timing.quietMS) overdueMs=\(timing.overdueMS)")
            #endif
            link.peripheral(device, didUpdateValueFor: rx, error: nil)
            do {
                _ = try await link.exchange("0105", timeout: 3)
                fatalError("Do not reuse a timed-out link")
            } catch OBDError.disconnected {}
            precondition(device.writes.count == 2)
            print("PASS real BLETransport, simulated GATT: control valid, full ATRV+ACK before \(gap)s pause, timeout and one release")
        }
    }
}
