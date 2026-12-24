import Foundation
@testable import CarGaugeCore

/// Compile twice, once against the unmodified build 28 module and once against
/// this checkout. Only on-disk files cross the two process boundaries.
@main struct Upgrade28 {
    static func main() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let archive = TelemetryArchive(url: directory.appendingPathComponent("History.sqlite3"))
        let settings = directory.appendingPathComponent("standby.json")
        let log = CarPlayDiagnosticJournal(directory: directory.appendingPathComponent("journal"),
                                            appVersion: "0.10.0+28", osVersion: "fixture")
        let epoch = Date(timeIntervalSince1970: 1_798_000_000)
        let adapter = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let pdf = Data("%PDF-1.4\n%fixture\n".utf8)
        if CommandLine.arguments[1] == "write" {
            let note = MaintenanceAttachment(filename: "receipt.pdf", mediaType: "application/pdf", data: pdf)
            let service = MaintenanceRecord(date: .init(epoch, certainty: .approximate),
                comment: "Масло и фильтр", work: [.init(componentID: "engine-oil"), .init(componentID: "oil-filter")],
                attachments: [note])
            _ = try await archive.applyMaintenance(.saveRecord(service))
            _ = try await archive.applyMaintenance(.saveOdometer(.init(date: epoch, odometer: .init(123456))))
            _ = try await archive.applyMaintenance(.saveFill(.init(date: .init(epoch), odometer: .init(123456),
                                                                  litres: 28.5, fullTank: true)))
            try await archive.setOperatingPrice(rubles: 62.40, effective: epoch)
            _ = try await archive.startCalibration(odometer: 123456, at: epoch)
            let owner = UUID()
            for second: Double in [0,2,4,19,21] {
                let stamp = epoch + second
                let coolant = DriveReading(signal: .coolant, value: 55, bytes: [95],
                                           timestamp: stamp, monotonic: second)
                let frame = TripFrame(timestamp: stamp, monotonic: second, readings: [coolant],
                                      rpm: 850, speed: 0, fuel: nil, estimatedEngineStart: epoch-600, connectedAt: epoch)
                _ = try await archive.record(owner: owner, frame: frame)
            }
            var survey = DiagnosticReport(startedAt: epoch+22, firstObservedCoolantAt: epoch, adapterName: "CI",
                                          adapterIdentification: "ELM327", source: .vehicle, stationaryConfirmedByUser: true)
            survey.transportProtocol = .can11Bit500
            survey.state = .completed
            survey.finishedAt = epoch+23
            survey.codes.append(.init(status: .stored, replyGroups: [["P0133"]]))
            try await archive.saveDiagnostic(survey, owner: owner)
            try await archive.end(owner: owner, reason: "engine_stopped")
            try await log.markIncident(session: UUID(), at: epoch)
            var waiting = AdapterStandby(adapter: adapter)
            waiting.manualStart()
            waiting.engineObserved()
            precondition(waiting.beginBackgroundRecovery(at: epoch))
            var paused = waiting
            paused.manualStop()
            try JSONEncoder().encode([waiting, paused]).write(to: settings)
        } else {
            var plans = try JSONDecoder().decode([AdapterStandby].self, from: Data(contentsOf: settings))
            plans[0].restore(at: epoch+5)
            plans[1].restore(at: epoch+5)
            precondition(plans[0].adapter == adapter && plans[0].recoveringDrive && plans[0].recovery?.remaining(at: epoch+5) == 115)
            precondition(plans[1].phase == .paused && plans[1].adapter == adapter)
            let ledger = try await archive.readMaintenance()
            precondition(ledger.records.count == 1 && ledger.records.first?.comment == "Масло и фильтр")
            precondition(ledger.records[0].attachments.first?.data == pdf && ledger.records[0].work.count == 2)
            precondition(ledger.fills.first?.litres == 28.5 && ledger.odometers.first?.odometer.value == 123456)
            let calibration = try await archive.calibration()
            precondition(calibration.initialOdometer == 123456)
            let history = try await archive.recentTrips()
            precondition(history.count == 1)
            let codes = try await archive.dtcFindings()
            precondition(codes.first?.code == "P0133")
            let events = try await log.report(from: epoch-1, through: epoch+1).events
            precondition(events.count == 1 && events.first?.kind == .incident)
            print("PASS build 28 -> 30: service, attachment, receipt, DTC, odometer, fill, trip, calibration, journal, pending drive and manual stop")
        }
    }
}
