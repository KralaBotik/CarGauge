import Foundation

public struct VehicleParameterID: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

public enum VehicleDataOrigin: Codable, Equatable, Sendable {
    case anonymousECU(protocolID: String?)
    case identifiedECU(protocolID: String, responder: String)
    case adapter
    case model(id: String, revision: Int)
    case iPhone
    case ownerConfirmed
    case unknown
}

public enum VehicleDataAvailability: String, Codable, Sendable {
    case notChecked, advertised, confirmed, unconfirmed, unavailable
    case temporaryFailure, ambiguous, stale, malformed
}

public struct VehicleParameter: Codable, Equatable, Sendable, Identifiable {
    public enum Purpose: String, Codable, Sendable {
        case safety, motion, fuel, trip, diagnostic, secondary, slow, inspection
    }

    public let id: VehicleParameterID
    public let title: String
    public let meaning: String
    public let unit: String
    public let module: String?
    public let protocolFamily: String?
    public let readCommand: String?
    public let decoding: String?
    public let decoderVersion: Int
    public let validRange: ClosedRange<Double>?
    public let purpose: Purpose
    public let targetInterval: Double?
    public let maximumAge: Double?
    public let presentationAge: Double?
    public let fuelInputAge: Double?
    public let interpretationLimit: String
}

public struct VehicleObservation: Codable, Equatable, Sendable {
    public let parameter: VehicleParameterID
    public let value: Double?
    public let rawBytes: [UInt8]
    public let requestedAt: Date?
    public let receivedAt: Date
    public let receivedMonotonic: Double
    public let source: VehicleDataOrigin
    public let quality: VehicleDataAvailability
    public let decoderVersion: Int

    public func availability(at time: Double, maximumAge: Double) -> VehicleDataAvailability {
        guard quality == .confirmed else { return quality }
        guard time.isFinite, receivedMonotonic.isFinite, time >= receivedMonotonic,
              time - receivedMonotonic <= maximumAge else { return .stale }
        return .confirmed
    }
}

/// Unknown means the acquisition layer has no proven source. A future source
/// supplies typed observations here, without changing the refuelling ledger.
public protocol VehicleFuelLevelSource: Sendable {
    func latestLevel() async -> VehicleObservation?
}

public enum VehicleParameterRegistry {
    public static let odometer = VehicleParameterID(rawValue: "vehicle.odometer")
    public static let engineHours = VehicleParameterID(rawValue: "vehicle.total-engine-hours")
    public static let fuelLevel = VehicleParameterID(rawValue: "vehicle.fuel-level")
    public static let fuelRate = VehicleParameterID(rawValue: "vehicle.fuel-rate")
    public static let injectionDuration = VehicleParameterID(rawValue: "engine.injection-duration")

    public static var parameters: [VehicleParameter] {
        DriveSignal.allCases.map(parameter) + [
            unavailable(odometer, "Общий одометр", "км"),
            unavailable(engineHours, "Суммарная работа двигателя", "ч"),
            unavailable(fuelLevel, "Уровень топлива", "%"),
            unavailable(fuelRate, "Расход топлива по ЭБУ", "л/ч"),
            unavailable(injectionDuration, "Длительность импульса впрыска", "мс")
        ]
    }

    private static func unavailable(_ id: VehicleParameterID, _ title: String, _ unit: String) -> VehicleParameter {
        .init(id: id, title: title, meaning: title, unit: unit, module: nil, protocolFamily: nil,
              readCommand: nil, decoding: nil, decoderVersion: 1, validRange: nil, purpose: .inspection,
              targetInterval: nil, maximumAge: nil, presentationAge: nil, fuelInputAge: nil,
              interpretationLimit: "Профиль чтения не подтверждён")
    }

    public static func parameter(_ signal: DriveSignal) -> VehicleParameter {
        let wire = signal.command
        let adapter = signal == .adapterVoltage
        let (equation, range): (String, ClosedRange<Double>?) = switch signal {
        case .coolant, .intake, .ambient: ("A − 40", -40...215)
        case .map, .speed: ("A", 0...255)
        case .rpm: ("(256A + B) / 4", 0...16383.75)
        case .ecuVoltage: ("(256A + B) / 1000", 0...65.535)
        case .adapterVoltage: ("Десятичный ответ ATRV в В", nil)
        case .runTime, .distanceSinceClear, .distanceWithMIL: ("256A + B", 0...65535)
        case .load, .throttle, .relativeThrottle, .evaporativePurge: ("100A / 255", 0...100)
        case .absoluteLoad: ("100 × (256A + B) / 255", 0...(65535 * 100 / 255))
        case .shortTrim, .longTrim: ("100 × (A − 128) / 128", -100...(127 * 100 / 128))
        case .timing: ("A / 2 − 64", -64...63.5)
        case .oxygen1, .oxygen2: ("A / 200", 0...1.275)
        case .catalyst: ("(256A + B) / 10 − 40", -40...6513.5)
        case .commandedLambda: ("(256A + B) / 32768", 0...(65535.0 / 32768))
        case .fuelStatus, .monitors, .oxygenPresence, .currentMonitors, .standard: ("Биты статуса по SAE J1979", nil)
        case .warmups: ("A", 0...255)
        }

        return .init(id: .init(rawValue: adapter ? "elm.adapter-voltage" : "obd.mode01." + String(wire.suffix(2))),
            title: signal.title, meaning: signal.title, unit: signal.unit,
            module: adapter ? "ELM327" : "OBD, ответчик не установлен",
            protocolFamily: adapter ? "ELM327 AT" : "SAE J1979 Mode 01", readCommand: wire,
            decoding: equation, decoderVersion: 1, validRange: range, purpose: signal.purpose,
            targetInterval: signal.cadence, maximumAge: signal.pollDeadline, presentationAge: signal.displayLifetime,
            fuelInputAge: [.rpm, .map, .intake, .fuelStatus, .commandedLambda, .speed].contains(signal)
                ? signal.pollDeadline : nil,
            interpretationLimit: adapter ? "Оценка адаптера, не напряжение на клеммах" :
                (signal == .runTime ? "Время текущего запуска, счётчик насыщается" : "Маска поддержки не удостоверяет ответчика"))
    }

    public static func availability(for signal: DriveSignal, advertised: Bool?, sample: DriveReading?,
                                    at now: Double) -> VehicleDataAvailability {
        guard let sample else {
            return advertised.map { $0 ? .advertised : .unconfirmed } ?? .notChecked
        }
        return sample.vehicleObservation.availability(at: now, maximumAge: signal.pollDeadline)
    }
}

/// A match is compatibility evidence, never proof that this is the same car.
public struct VehicleConnectionProfile: Codable, Equatable, Sendable {
    public let profile: VehicleProfile
    public let adapterID: UUID
    public let protocolID: String
    public let masks: [UInt8: UInt32]

    public init?(profile: VehicleProfile, adapterID: UUID?, protocolID: String?, masks: [UInt8: UInt32]) {
        guard let adapterID, let protocolID, !protocolID.isEmpty,
              profile.acceptsAdvertisedCapabilities(masks) else { return nil }
        self.profile = profile
        self.adapterID = adapterID
        self.protocolID = protocolID
        self.masks = masks
    }
}

extension DriveReading {
    public var vehicleObservation: VehicleObservation {
        let descriptor = VehicleParameterRegistry.parameter(signal)
        let source: VehicleDataOrigin = signal == .adapterVoltage ? .adapter : .anonymousECU(protocolID: protocolID)
        let state: VehicleDataAvailability = switch quality {
        case .received: .confirmed
        case .noData: .temporaryFailure
        case .unsupported: .unavailable
        case .malformed: .malformed
        case .ambiguous: .ambiguous
        }
        return .init(parameter: descriptor.id, value: value, rawBytes: bytes, requestedAt: requestedAt,
                     receivedAt: timestamp, receivedMonotonic: monotonic, source: source, quality: state,
                     decoderVersion: descriptor.decoderVersion)
    }
}

extension DriveSignal {
    public var purpose: VehicleParameter.Purpose {
        switch self {
        case .coolant: .safety
        case .rpm, .speed: .motion
        case .map, .intake, .fuelStatus, .commandedLambda: .fuel
        case .runTime: .trip
        case .monitors, .currentMonitors, .oxygenPresence, .standard: .diagnostic
        case .distanceWithMIL, .warmups, .distanceSinceClear: .slow
        default: .secondary
        }
    }

}
