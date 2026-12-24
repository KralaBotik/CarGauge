// Linux delegate driver. The central does not deliver any events on its own.
import Foundation

public let CBCentralManagerOptionRestoreIdentifierKey = "id"
public let CBCentralManagerOptionShowPowerAlertKey = "alert"
public let CBConnectPeripheralOptionStartDelayKey = "delay"
public let CBCentralManagerRestoredStatePeripheralsKey = "peers"
public enum CBManagerState: Int { case unknown, resetting, unsupported, unauthorized, poweredOff, poweredOn }
public enum CBPeripheralState: Int { case disconnected, connecting, connected, disconnecting }
public protocol CBCentralManagerDelegate: AnyObject {}
@MainActor public final class CBPeripheral {
    public let identifier: UUID
    public var state: CBPeripheralState = .disconnected
    public init(_ id: UUID) { identifier = id }
    #if GATT_DRIVER
    public weak var delegate: (any CBPeripheralDelegate)?
    public var name: String?
    public var services: [CBService]?
    public var canSendWriteWithoutResponse = true
    public private(set) var writes: [Data] = []
    public func discoverServices(_ ids: [CBUUID]?) {}
    public func discoverCharacteristics(_ ids: [CBUUID]?, for service: CBService) {}
    public func setNotifyValue(_ enabled: Bool, for characteristic: CBCharacteristic) { characteristic.isNotifying = enabled }
    public func maximumWriteValueLength(for type: CBCharacteristicWriteType) -> Int { 20 }
    public func writeValue(_ data: Data, for characteristic: CBCharacteristic, type: CBCharacteristicWriteType) {
        writes.append(data)
    }
    #endif
}
@MainActor public final class CBCentralManager {
    public static var latest: CBCentralManager?
    public weak var delegate: (any CBCentralManagerDelegate)?
    public var state: CBManagerState = .poweredOn
    public var cached: [CBPeripheral] = []
    public var linked: [CBPeripheral] = []
    public var lookups = 0
    public var delays: [Double] = []
    public var cancellations = 0
    public init(delegate: any CBCentralManagerDelegate, queue: DispatchQueue, options: [String:Any] = [:]) {
        self.delegate = delegate
        Self.latest = self
    }
    public func retrievePeripherals(withIdentifiers ids: [UUID]) -> [CBPeripheral] {
        lookups += 1
        return cached.filter { ids.contains($0.identifier) }
    }
    public func retrieveConnectedPeripherals(withServices services: [String]) -> [CBPeripheral] { linked }
    public func cancelPeripheralConnection(_ item: CBPeripheral) {
        cancellations += 1
        item.state = .disconnecting
    }
    public func connect(_ item: CBPeripheral, options: [String:Any]?) {
        precondition(item.state == .disconnected || (item.state == .connected && linked.contains { $0 === item }), "Overlap with a pending, retiring or live connection")
        item.state = .connecting
        delays.append((options?[CBConnectPeripheralOptionStartDelayKey] as? NSNumber)?.doubleValue ?? 0)
    }
}

public let CBErrorDomain = "CBErrorDomain"
public let CBATTErrorDomain = "CBATTErrorDomain"
public enum CBError {
    public enum Code: Int { case invalidParameters = 1 }
}
