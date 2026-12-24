import Foundation

public enum SupplementarySensor: Hashable, Sendable {
    case rpm, voltage
}

public enum SupplementaryTimeout: LocalizedError, Equatable, Sendable {
    case rpm, ecuVoltage, adapterVoltage

    public var sensor: SupplementarySensor { self == .rpm ? .rpm : .voltage }

    public var errorDescription: String? {
        switch self {
        case .rpm: "Истекло время ожидания оборотов"
        case .ecuVoltage: "ЭБУ не ответил на запрос напряжения"
        case .adapterVoltage: "Адаптер не ответил на запрос напряжения"
        }
    }
}

/// Carries recovery choices across new links in the same measurement run.
public struct SupplementaryRecovery: Sendable {
    public private(set) var initialVoltageSource: VoltageSource = .ecu
    public private(set) var skippedSensors: Set<SupplementarySensor> = []

    private var resumeAt: [SupplementarySensor: Double] = [:]
    private var attempts: [SupplementarySensor: Int] = [:]
    private var voltageNeedsPrimary = false
    private var primaryCount = 0

    /// A slow reconnect must not consume the entire voltage backoff. Require
    /// three consecutive live primary pairs on this link before retrying ATRV.
    public var allowsVoltage: Bool { !voltageNeedsPrimary || primaryCount >= 3 }

    public mutating func beginLink() { primaryCount = 0 }

    public mutating func primaryPair(running: Bool) {
        primaryCount = running ? min(3, primaryCount + 1) : 0
    }

    public init() {}

    public mutating func retryDue(at time: Double) {
        for (sensor, due) in resumeAt where time >= due {
            skippedSensors.remove(sensor)
            resumeAt[sensor] = nil
        }
    }

    public mutating func received(_ sensor: SupplementarySensor) {
        attempts[sensor] = nil
        if sensor == .voltage { voltageNeedsPrimary = false }
    }

    public mutating func record(_ timeout: SupplementaryTimeout, at time: Double = DriveClock.now) {
        if timeout == .ecuVoltage {
            initialVoltageSource = .adapter
        } else {
            if timeout == .adapterVoltage {
                voltageNeedsPrimary = true
                primaryCount = 0
                initialVoltageSource = .adapter
            }
            skippedSensors.insert(timeout.sensor)
            let sensor = timeout.sensor
            let count = min((attempts[sensor] ?? 0) + 1, 3)
            attempts[sensor] = count
            let delays: [Double] = sensor == .rpm ? [3, 8, 15] : [5, 20, 60]
            resumeAt[sensor] = time + delays[count - 1]
        }
    }
}

@MainActor public final class ELM327Client {
    public static let initializationCommands = ["ATZ", "ATE0", "ATL0", "ATS0", "ATH0", "ATSP0"]
    public static let allowedCommands = Set(initializationCommands + OBDPID.allCases.map(\.rawValue)
                                            + OBDSupportPage.allCases.map(\.rawValue) + ["ATRV"]).union(DiagnosticRequest.allowed).union(DriveSignal.extra.map(\.command))

    private let transport: any OBDTransport
    private var voltageSource: VoltageSource = .ecu
    private var rpmRetryAfter: Double?
    private var voltageRetryAfter: Double?
    private let tick: () -> Double
    public var onCommand: ((String, Double, Bool) -> Void)?
    public private(set) var attemptedVoltage = false
    public private(set) var rpmFailure: DriveReading.Quality?
    private var sequenceInProgress = false
    private var initialCoolant: Reading?
    public private(set) var lastCommandDuration: TimeInterval?
    public private(set) var lastCommand: String?
    public private(set) var adapterIdentification: String?
    public private(set) var latestDriveReadings: [DriveSignal: DriveReading] = [:]

    public init(transport: any OBDTransport, tick: @escaping () -> Double = { DriveClock.now }) {
        self.tick = tick
        self.transport = transport
    }

    public func initialize(voltageSource: VoltageSource = .ecu) async throws {
        try beginSequence()
        defer { sequenceInProgress = false }
        initialCoolant = nil
        latestDriveReadings.removeAll()
        adapterIdentification = nil
        self.voltageSource = voltageSource
        rpmRetryAfter = nil
        voltageRetryAfter = nil
        for command in Self.initializationCommands {
            try Task.checkCancellation()
            let response = try await exchange(command, timeout: 5)
            let lines = try OBDDecoder.lines(response, echo: command)
            if command == "ATZ" {
                guard let banner = lines.first(where: { $0.contains("ELM327") }) else {
                    throw OBDError.malformedResponse
                }
                adapterIdentification = String(banner.prefix(128))
            } else {
                guard lines == ["OK"] else { throw OBDError.malformedResponse }
            }
        }
        // The first OBD request may perform a slow automatic protocol search.
        initialCoolant = try await readPrimary(.coolant, signal: .coolant, timeout: 15)
    }

    public func readCoolant() async throws -> Reading {
        try beginSequence()
        defer { sequenceInProgress = false }
        if let initialCoolant {
            self.initialCoolant = nil
            if initialCoolant.isFresh(at: Date()) { return initialCoolant }
        }
        return try await readPrimary(.coolant, signal: .coolant, timeout: 3)
    }

    /// Discovery is optional and may report nothing on healthy cars. A timed-out request
    /// still invalidates the link, so transport failures are propagated to the session.
    public func probeSupport(_ page: OBDSupportPage) async throws -> OBDSupportMask? {
        try beginSequence()
        defer { sequenceInProgress = false }
        let response = try await exchange(page.rawValue, timeout: 2)
        try Task.checkCancellation()
        do {
            return try OBDDecoder.supportMask(page, response: response)
        } catch let error as OBDError where error.isMissingSample || error == .unsupported {
            // A missing, malformed, or unsupported mask is advisory. Explicit ELM and
            // bus errors still leave the adapter session in an unknown state.
            return nil
        }
    }

    /// Coolant is published first by the caller; slow optional sensors never hide it.
    public func readSupplementary(source: DataSource, coolant: Reading,
                                  skipping sensors: Set<SupplementarySensor> = [],
                                  includeVoltage: Bool = true, nextCoolantAt: Double = .infinity,
                                  onRPM: ((Reading?) -> Void)? = nil) async throws -> TelemetrySnapshot {
        try beginSequence()
        defer { sequenceInProgress = false }
        var rpm: Reading?
        latestDriveReadings[.rpm] = nil
        latestDriveReadings[.ecuVoltage] = nil
        latestDriveReadings[.adapterVoltage] = nil
        attemptedVoltage = false
        rpmFailure = nil
        if !sensors.contains(.rpm) && (rpmRetryAfter.map { $0 <= tick() } ?? true) {
            let response = try await exchangeOptional(OBDPID.rpm.rawValue, timeoutFailure: .rpm)
            do {
                rpm = try acceptPrimary(.rpm, signal: .rpm, response: response)
                rpmRetryAfter = nil
            } catch OBDError.unsupported {
                rpmFailure = .unsupported
                rpmRetryAfter = tick() + 15
            } catch let error as OBDError where error.isMissingSample {
                rpmFailure = error == .noData ? .noData : (error == .ambiguousResponse ? .ambiguous : .malformed)
                rpmRetryAfter = tick() + 2
            }
        }
        try Task.checkCancellation()
        onRPM?(rpm)
        try Task.checkCancellation()
        var voltage: Reading?
        if includeVoltage && tick() < nextCoolantAt && !sensors.contains(.voltage) && (voltageRetryAfter.map { $0 <= tick() } ?? true) {
            attemptedVoltage = true
            if voltageSource == .ecu {
                let response = try await exchangeOptional(OBDPID.moduleVoltage.rawValue, timeoutFailure: .ecuVoltage)
                do {
                    voltage = try acceptPrimary(.moduleVoltage, signal: .ecuVoltage, response: response)
                } catch let error as OBDError where error.isMissingSample || error == .unsupported {
                    voltageSource = .adapter
                }
            }
            if voltageSource == .adapter && tick() < nextCoolantAt {
                let response = try await exchangeOptional("ATRV", timeoutFailure: .adapterVoltage)
                do {
                    let value = try OBDDecoder.adapterVoltage(response)
                    let reading = Reading(value, at: .now)
                    voltage = reading
                    latestDriveReadings[.adapterVoltage] = DriveReading(signal: .adapterVoltage, value: value,
                        bytes: Array(response.utf8), timestamp: reading.timestamp, monotonic: DriveClock.now)
                } catch OBDError.unsupported {
                    voltageRetryAfter = tick() + 60
                } catch let error as OBDError where error.isMissingSample {
                    voltageRetryAfter = tick() + 2
                }
            }
        }
        try Task.checkCancellation()
        return TelemetrySnapshot(source: source, coolant: coolant, rpm: rpm, voltage: voltage, voltageSource: voltageSource)
    }

    public func engineObservation(coolant: Reading, rpm: Reading?, at date: Date) -> AutonomousStartProbePolicy.EngineObservation {
        guard let temperature = latestDriveReadings[.coolant], temperature.timestamp == coolant.timestamp,
              let speed = latestDriveReadings[.rpm], speed.timestamp == rpm?.timestamp,
              temperature.quality == .received, speed.quality == .received else { return .insufficient }
        return AutonomousStartProbePolicy.classify(coolant: coolant, rpm: rpm, at: date)
    }

    func exchangeDiagnostic(_ request: DiagnosticRequest) async throws -> String {
        try beginSequence()
        defer { sequenceInProgress = false }
        return try await exchange(request.wire, timeout: 2)
    }

    private func exchange(_ command: String, timeout: TimeInterval) async throws -> String {
        lastCommand = command
        let sent = tick()
        var accepted = false
        defer {
            let duration = tick() - sent
            lastCommandDuration = duration
            onCommand?(command, duration, accepted)
        }
        let response = try await transport.exchange(command, timeout: timeout)
        try Task.checkCancellation()
        // The system can suspend both a deadline task and the callback queue.
        // Never time-stamp a late BLE completion as a new measurement.
        guard tick() - sent <= timeout else { throw OBDError.timeout }
        accepted = true
        return response
    }

    private func exchangeOptional(_ command: String, timeoutFailure: SupplementaryTimeout) async throws -> String {
        do {
            return try await exchange(command, timeout: 3)
        } catch OBDError.timeout {
            // A timeout invalidates the link. Any fallback starts after a fresh handshake.
            throw timeoutFailure
        }
    }

    private func beginSequence() throws {
        try Task.checkCancellation()
        guard !sequenceInProgress else { throw OBDError.busy }
        sequenceInProgress = true
    }

    public func readDriveSignal(_ signal: DriveSignal) async throws -> DriveReading {
        guard DriveSignal.extra.contains(signal), Self.allowedCommands.contains(signal.command) else { throw OBDError.unsupported }
        try beginSequence()
        defer { sequenceInProgress = false }
        let response = try await exchange(signal.command, timeout: 2)
        try Task.checkCancellation()
        let now = Date()
        let monotonic = DriveClock.now
        let quality: DriveReading.Quality
        do {
            return try DriveReading.decode(signal, response: response, timestamp: now, monotonic: monotonic)
        } catch OBDError.noData {
            quality = .noData
        } catch OBDError.unsupported {
            quality = .unsupported
        } catch OBDError.malformedResponse {
            quality = .malformed
        } catch OBDError.ambiguousResponse {
            quality = .ambiguous
        } catch DiagnosticWireError.negative {
            quality = .unsupported
        }
        return DriveReading(signal: signal, value: nil, bytes: Array(response.utf8), timestamp: now,
                            monotonic: monotonic, quality: quality)
    }

    private func readPrimary(_ pid: OBDPID, signal: DriveSignal, timeout: TimeInterval) async throws -> Reading {
        let response = try await exchange(pid.rawValue, timeout: timeout)
        try Task.checkCancellation()
        return try acceptPrimary(pid, signal: signal, response: response)
    }

    private func acceptPrimary(_ pid: OBDPID, signal: DriveSignal, response: String) throws -> Reading {
        let value = try OBDDecoder.decode(pid, response: response)
        let received = Date()
        let monotonic = DriveClock.now
        do {
            latestDriveReadings[signal] = try DriveReading.decode(signal, response: response, timestamp: received, monotonic: monotonic)
        } catch {
            // Equal anonymous answers can still support the established dashboard decoder.
            // They do not provide a unique input to the fuel model.
            latestDriveReadings[signal] = DriveReading(signal: signal, value: value, bytes: Array(response.utf8),
                timestamp: received, monotonic: monotonic, quality: .ambiguous)
        }
        return Reading(value, at: received)
    }
}
