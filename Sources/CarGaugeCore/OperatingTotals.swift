import Foundation

/// Coverage is measured against recorded elapsed time. It excludes the
/// unrecorded period before a late connection and time between recordings.
public struct OperatingTotals: Sendable {
    public internal(set) var trips = 0
    public internal(set) var lateStarts = 0
    public internal(set) var clockChanges = 0
    public internal(set) var gaps = 0
    public internal(set) var elapsedSeconds = 0.0
    public internal(set) var observedEngineSeconds = 0.0
    public internal(set) var distanceSeconds = 0.0
    public internal(set) var idleSeconds = 0.0
    public internal(set) var movingSeconds = 0.0
    public internal(set) var transitionSeconds = 0.0
    public internal(set) var fuelSeconds = 0.0
    public internal(set) var pairedSeconds = 0.0
    public internal(set) var pricedSeconds = 0.0
    public internal(set) var idleFuelSeconds = 0.0
    public internal(set) var pricedIdleSeconds = 0.0
    public internal(set) var pricedPairedSeconds = 0.0
    public internal(set) var refuels = 0
    public internal(set) var unknownRefuelCosts = 0
    public internal(set) var distanceKm: Double?
    public internal(set) var peakSpeed: Double?
    public internal(set) var litres: Double?
    public internal(set) var idleLitres: Double?
    public internal(set) var purchasedLitres: Double?
    public internal(set) var tripCost: Double?
    public internal(set) var idleCost: Double?
    public internal(set) var refuelCost: Double?

    public var meanSpeed: Double? {
        guard let distanceKm, distanceSeconds > 0 else { return nil }
        return distanceKm * 3600 / distanceSeconds
    }

    public var idleFraction: Double? { distanceSeconds > 0 ? idleSeconds / distanceSeconds : nil }
    public var fuelCoverage: Double? { elapsedSeconds > 0 ? fuelSeconds / elapsedSeconds : nil }
    public var averageLitresPer100km: Double? { pairedKm > 0 ? pairedLitres * 100 / pairedKm : nil }
    public var costPerKm: Double? { pricedKm > 0 ? pairedCost / pricedKm : nil }

    private var pairedLitres = 0.0
    private var pairedKm = 0.0
    private var pricedKm = 0.0
    private var pairedCost = 0.0
    private var lastTrip: Int64?
    private var inGap = false

    mutating func receipt(_ fill: MaintenanceFill) {
        refuels += 1
        purchasedLitres = (purchasedLitres ?? 0) + fill.litres
        if let minor = fill.knownCost, minor >= 0 {
            refuelCost = (refuelCost ?? 0) + Double(minor) / 100
        } else {
            unknownRefuelCosts += 1
        }
    }

    // All intervals for a given recording are processed together, even
    // when the period contains several calendar buckets and price changes.
    mutating func register(id: Int64, late: Bool, speed: Double? = nil) {
        if id != lastTrip {
            trips += 1
            if late { lateStarts += 1 }
            lastTrip = id
            inGap = false
        }
        if let speed { peakSpeed = max(speed, peakSpeed ?? speed) }
    }

    mutating func add(_ interval: OperatingInterval, price: Double?) {
        let duration = interval.seconds
        elapsedSeconds += duration
        if interval.gap {
            if !inGap { gaps += 1 }
            inGap = true
            return
        }
        inGap = false
        guard interval.running else { return }
        observedEngineSeconds += duration
        if let km = interval.km {
            distanceKm = (distanceKm ?? 0) + km
            distanceSeconds += duration
            if interval.idle { idleSeconds += duration }
            else if interval.moving { movingSeconds += duration }
            else { transitionSeconds += duration }
        }
        guard let volume = interval.litres else { return }
        fuelSeconds += duration
        litres = (litres ?? 0) + volume
        if interval.idle {
            idleFuelSeconds += duration
            idleLitres = (idleLitres ?? 0) + volume
        }
        if let km = interval.km {
            pairedSeconds += duration
            pairedKm += km
            pairedLitres += volume
        }
        guard let price else { return }
        let cost = volume * price
        pricedSeconds += duration
        tripCost = (tripCost ?? 0) + cost
        if interval.idle {
            pricedIdleSeconds += duration
            idleCost = (idleCost ?? 0) + cost
        }
        if let km = interval.km {
            pricedPairedSeconds += duration
            pricedKm += km
            pairedCost += cost
        }
    }
}

struct OperatingInterval {
    let seconds: Double
    var gap = false
    var running = false
    var idle = false
    var moving = false
    var km: Double?
    var litres: Double?
}
