import Foundation

/// A separate local log of the observation and publication paths. It never contains
/// raw replies, Bluetooth identifiers, sensor values or platform error descriptions.
public actor CarPlayDiagnosticJournal {
    public enum Kind: String, Codable, Sendable {
        case foreground, inactive, background
        case bleConnecting, bleConnected, bleDisconnected, bleRestored, bleError
        case obdTimeout, obdError, telemetry, temperatureState, fuelState
        case activityStarted, activityPublished, activityUpdateReturned, activityStale, activityEnded
        case pollStopped, retryScheduled, retryExhausted, backgroundBudgetExhausted, sessionBudgetExhausted
        case incident
        case bleExchangePhase, bleDeadlineOverrun, lastCoolantAge
        case engineEvidenceAge, driveRevalidation, foregroundProbe, voltageDeferred, pendingError, pendingDelayFallback
        case processLaunched, executionGap, coolantGap, pidFirstValue, pidStale, pidRecovered
        case bleWaiting, standbyDelayed, standbyHeld, standbyRadioOff, standbyDisabled
        case driveRecoveryRetry, driveRecoveryExhausted, driveRecoveryStable, driveRecoveryHandshakeFailed
        case driveRecoveryWaiting, driveRecoveryResumed, driveRecoveryExpired, driveRecoveryFailed
        case activityEndRequested, activityEndObserved, activityDismissed
        case engineUnconfirmed, commandSlow, pollOverrun, inputUnavailable
        case autonomyArmed, autonomyRestored, autonomyAdapterConnected, autonomyEngineObserved
        case autonomyEngineStopped, autonomyInconclusive, autonomyActivityNeedsUserAction, autonomyCancelled
        case tripSignalIgnored, tripSignalDuplicate, tripSignalJoined, tripSignalWaiting, tripSignalExpedited
        case tripActivitySkipped, tripActivityReused
        case monitoringControlInvoked, monitoringControlFailed
        case retryWoke, retrySuppressed, pendingSubmitted, pendingCompleted, linkReleased, pendingCancelled, pendingRetired
        case adapterLookup, adapterLookupRetry, adapterRetry, adapterRetryExhausted
        case centralState, tripSignalReceived, tripSignalReplaced, ignoredCallback, handoff
    }

    public enum Reason: String, Codable, Sendable {
        case manual, engineOff, bluetoothUnavailable, transport, coreBluetooth, timeout, invalidResponse
        case writeQueued, awaitingAck, awaitingPrompt, partialFrame, frameAwaitingAck, settlingFrame, delivered
        case attError, otherDomain, invalidParameters, systemStale
        case peripheralMissing, cachedPeripheral, connectedPeripheral, peripheralStateUnknown
        case profileUnsupported, radioResetting, radioOff, radioUnsupported, radioUnauthorized, radioUnknown
        case prematureConnection, invalidHandoff, handoffLost, staleOwner, retiringConnection
        case connectFailed, pendingDisconnected, pendingTimeout, intentExpired, pendingAdapter
        case noData, outOfRange, background, stale, timeLimit, denied, interrupted, unknown, activityVisibility
    }

    public struct Event: Codable, Equatable, Sendable {
        public let kind: Kind
        public let session: UUID
        public let date: Date
        public let appVersion: String
        public let osVersion: String
        public let source: DataSource?
        public let command: String?
        public let reason: Reason?
        public let code: Int?
        public let sampleDate: Date?
        public let temperature: ThermalLevel?
        public let fuelCurrent: Bool?
        public let publication: UInt64?
    }

    public struct Report: Encodable, Sendable {
        public let schemaVersion = 1
        public let from: Date
        public let through: Date
        public let events: [Event]
        public let droppedPendingEventsSinceLaunch: Int

        fileprivate func json() throws -> Data {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .millisecondsSince1970
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            return try encoder.encode(self)
        }
    }

    private let directory: URL
    private let appVersion: String
    private let osVersion: String
    private let maximumFileBytes: Int
    private let maximumFiles: Int
    private var directoryReady = false
    private var pending: [Data] = []
    private var droppedPendingEvents = 0
    private var flushTask: Task<Void, Never>?
    private var lastTelemetry: (session: UUID, at: ContinuousClock.Instant)?
    private let encoder = JSONEncoder()

    public init(directory: URL, appVersion: String, osVersion: String,
                maximumFileBytes: Int = 256 * 1024, maximumFiles: Int = 3) {
        self.directory = directory
        self.appVersion = Self.versionLabel(appVersion)
        self.osVersion = Self.versionLabel(osVersion)
        self.maximumFileBytes = max(512, min(256 * 1024, maximumFileBytes))
        self.maximumFiles = max(1, min(3, maximumFiles))
        encoder.dateEncodingStrategy = .millisecondsSince1970
    }

    deinit { flushTask?.cancel() }

    public func record(_ kind: Kind, session: UUID, at date: Date = .now,
                       command: String? = nil, reason: Reason? = nil, code: Int? = nil,
                       sampleDate: Date? = nil, temperature: ThermalLevel? = nil, fuelCurrent: Bool? = nil,
                       publication: UInt64? = nil, source: DataSource? = nil) {
        if kind == .telemetry {
            let now = ContinuousClock.now
            if let lastTelemetry, lastTelemetry.session == session,
               lastTelemetry.at.duration(to: now) < .seconds(15) { return }
            lastTelemetry = (session, now)
        }
        let safeCommand = command.flatMap { Self.commands.contains($0) ? $0 : nil }
        appendEvent(.init(kind: kind, session: session, date: date, appVersion: appVersion,
                          osVersion: osVersion, source: source, command: safeCommand, reason: reason,
                          code: code, sampleDate: sampleDate, temperature: temperature,
                          fuelCurrent: fuelCurrent, publication: publication))
        if pending.count >= 32 || kind == .background || kind == .pollStopped {
            try? flush()
        }
        scheduleFlush()
    }

    public func markIncident(session: UUID, at date: Date = .now) throws {
        record(.incident, session: session, at: date)
        try flush()
    }

    /// Appends queued lines to the current file, rotating before it exceeds the bound.
    public func flush() throws {
        guard !pending.isEmpty else { return }
        try prepareDirectory()
        while let first = pending.first {
            let current = logFile(0)
            let size = try regularFileSize(current) ?? 0
            // Reserve a byte to isolate any truncated line left by an interrupted process.
            if size > 0 && size + 1 + first.count > maximumFileBytes { try rotate() }
            let capacity = maximumFileBytes - (try regularFileSize(current) ?? 0) - 1
            var data = Data()
            var written = 0
            for line in pending {
                guard data.count + line.count <= capacity else { break }
                data.append(line)
                written += 1
            }
            guard written > 0 else { throw JournalError.invalidFile }
            try append(data, to: current)
            pending.removeFirst(written)
        }
        flushTask?.cancel()
        flushTask = nil
    }

    public func report(from: Date, through: Date) throws -> Report {
        guard from.timeIntervalSince1970.isFinite, through.timeIntervalSince1970.isFinite,
              from <= through else { throw JournalError.invalidPeriod }
        try flush()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        var records = [Event]()
        for index in (0..<maximumFiles).reversed() {
            let file = logFile(index)
            guard let size = try regularFileSize(file), size <= maximumFileBytes else { continue }
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            let data = try input.read(upToCount: maximumFileBytes + 1) ?? Data()
            guard data.count <= maximumFileBytes else { continue }
            for line in data.split(separator: 10) {
                // Skip a partial line after a process was stopped mid-write.
                if let event = try? decoder.decode(Event.self, from: Data(line)),
                   (from...through).contains(event.date) {
                    records.append(event)
                }
            }
        }
        return Report(from: from, through: through, events: records,
                      droppedPendingEventsSinceLaunch: droppedPendingEvents)
    }

    public func export(from: Date, through: Date) throws -> Data {
        try report(from: from, through: through).json()
    }

    public func exportDocument(from: Date, through: Date) throws
        -> (data: Data, eventCount: Int, droppedEvents: Int) {
        let report = try report(from: from, through: through)
        return (try report.json(), report.events.count, report.droppedPendingEventsSinceLaunch)
    }

    private func appendEvent(_ event: Event) {
        guard let data = try? encoder.encode(event), data.count + 2 <= maximumFileBytes else { return }
        // Bound memory even if file protection, quota or a filesystem error prevents writes.
        if pending.count == 64 {
            pending.removeFirst()
            droppedPendingEvents += 1
        }
        pending.append(data + Data([10]))
    }

    private func scheduleFlush() {
        guard !pending.isEmpty, flushTask == nil else { return }
        flushTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            await self?.timerFired()
        }
    }

    private func timerFired() {
        flushTask = nil
        try? flush()
    }

    private func prepareDirectory() throws {
        guard !directoryReady else { return }
        let files = FileManager.default
        #if os(iOS)
        try files.createDirectory(at: directory, withIntermediateDirectories: true,
                                  attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var protectedDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try protectedDirectory.setResourceValues(values)
        #else
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        #endif
        directoryReady = true
    }

    private func logFile(_ index: Int) -> URL {
        directory.appendingPathComponent("CarPlay-\(index).ndjson")
    }

    private func regularFileSize(_ url: URL) throws -> Int? {
        let info: [FileAttributeKey: Any]
        do {
            info = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
        guard (info[.type] as? FileAttributeType) == .typeRegular,
              let size = (info[.size] as? NSNumber)?.intValue, size >= 0 else {
            throw JournalError.invalidFile
        }
        return size
    }

    private func append(_ data: Data, to file: URL) throws {
        if try regularFileSize(file) == nil {
            #if os(iOS)
            try Data().write(to: file, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try Data().write(to: file, options: [.withoutOverwriting])
            #endif
        }
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        let oldSize = try handle.seekToEnd()
        do {
            if oldSize > 0 {
                try handle.seek(toOffset: oldSize - 1)
                let tail = try handle.read(upToCount: 1)
                try handle.seek(toOffset: oldSize)
                if tail != Data([10]) { try handle.write(contentsOf: Data([10])) }
            }
            try handle.write(contentsOf: data)
        } catch {
            try? handle.truncate(atOffset: oldSize)
            throw error
        }
    }

    private func rotate() throws {
        let files = FileManager.default
        let oldest = logFile(maximumFiles - 1)
        if try regularFileSize(oldest) != nil { try files.removeItem(at: oldest) }
        for index in (1..<maximumFiles).reversed() {
            let previous = logFile(index - 1)
            if try regularFileSize(previous) != nil { try files.moveItem(at: previous, to: logFile(index)) }
        }
    }

    private static let commands = Set(["ATZ", "ATE0", "ATL0", "ATS0", "ATH0", "ATSP0", "ATRV"]
        + OBDPID.allCases.map(\.rawValue) + OBDSupportPage.allCases.map(\.rawValue)
        + DriveSignal.allCases.map(\.command)).union(DiagnosticRequest.allowed)

    private static func versionLabel(_ input: String) -> String {
        String(input.filter { $0.isASCII && ($0.isLetter || $0.isNumber || " .()-+".contains($0)) }.prefix(48))
    }

    private enum JournalError: LocalizedError {
        case invalidPeriod, invalidFile

        var errorDescription: String? {
            switch self {
            case .invalidPeriod: "Начало периода должно быть раньше окончания."
            case .invalidFile: "Локальный журнал диагностики недоступен."
            }
        }
    }
}

/// Diagnostic-only. Track the last on-time boundary in memory. A delegate
/// first dispatched after suspension must not erase the stage we stalled in.
/// No payload, identifier, timer, file access or extra radio operation.
public struct BLEExchangeProgress: Sendable {
    private let deadline: Double
    private var lastProgress: Double
    private var partial = false
    public private(set) var stage: CarPlayDiagnosticJournal.Reason = .writeQueued

    public init(timeout: Double, at time: Double = DriveClock.now) {
        deadline = time + timeout
        lastProgress = time
    }

    public enum Step { case wrote(ack: Bool), fragment, prompt, acknowledged, delivered }

    public mutating func note(_ step: Step, at now: Double = DriveClock.now) {
        guard now >= lastProgress, now < deadline else { return }
        switch step {
        case .wrote(let ack): stage = ack ? .awaitingAck : .awaitingPrompt
        case .fragment:
            partial = true
            if stage != .awaitingAck { stage = .partialFrame }
        case .prompt: stage = stage == .awaitingAck ? .frameAwaitingAck : .settlingFrame
        case .acknowledged:
            stage = stage == .frameAwaitingAck ? .settlingFrame : (partial ? .partialFrame : .awaitingPrompt)
        case .delivered: stage = .delivered
        }
        lastProgress = now
    }

    public func timing(at now: Double) -> (quietMS: Int, overdueMS: Int) {
        func ms(_ seconds: Double) -> Int { Int(min(86_400, max(0, seconds)) * 1000) }
        return (ms(now - lastProgress), ms(now - deadline))
    }
}
