// Linux only. Minimal GATT value objects. All callbacks are driven by the test.
import Foundation
public protocol CBPeripheralDelegate: AnyObject {}
public let CBCentralManagerScanOptionAllowDuplicatesKey = "duplicates"
public let CBAdvertisementDataLocalNameKey = "name"
public let CBAdvertisementDataServiceUUIDsKey = "services"
public let CBAdvertisementDataManufacturerDataKey = "data"

public struct CBUUID: Hashable, Sendable {
    public let uuidString: String
    public init(string: String) { uuidString = string }
}

public enum CBCharacteristicWriteType { case withResponse, withoutResponse }
public struct CBCharacteristicProperties: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let write = Self(rawValue: 1)
    public static let writeWithoutResponse = Self(rawValue: 2)
    public static let indicate = Self(rawValue: 4)
    public static let notify = Self(rawValue: 8)
}

@MainActor public final class CBCharacteristic {
    public let uuid: CBUUID
    public let properties: CBCharacteristicProperties
    public var value: Data?
    public var isNotifying = false
    public init(_ id: String, _ properties: CBCharacteristicProperties) {
        uuid = CBUUID(string: id)
        self.properties = properties
    }
}

@MainActor public final class CBService {
    public let uuid: CBUUID
    public let characteristics: [CBCharacteristic]?
    public init(_ id: String, _ values: [CBCharacteristic]) {
        uuid = CBUUID(string: id)
        characteristics = values
    }
}

extension CBCentralManager {
    public func stopScan() {}
    public func scanForPeripherals(withServices: [CBUUID]?, options: [String:Any]?) {}
    public func retrieveConnectedPeripherals(withServices services: [CBUUID]) -> [CBPeripheral] { linked }
}
