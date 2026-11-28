import Foundation

public struct FuelPurchase: Equatable, Sendable {
    public let litres: Double
    public let priceMinor: Int64?
    public let totalMinor: Int64?

    public init?(litres: Double?, priceMinor: Int64?, totalMinor: Int64?) {
        guard litres.map({ $0.isFinite && $0 > 0 }) ?? true,
              priceMinor.map({ $0 >= 0 }) ?? true, totalMinor.map({ $0 >= 0 }) ?? true else { return nil }
        let resolvedVolume: Double
        if let litres {
            resolvedVolume = litres
        } else if let priceMinor, priceMinor > 0, let totalMinor, totalMinor > 0 {
            resolvedVolume = Double(totalMinor) / Double(priceMinor)
        } else {
            return nil
        }
        self.litres = resolvedVolume
        self.priceMinor = priceMinor ?? totalMinor.flatMap { Int64(exactly: (Double($0) / resolvedVolume).rounded()) }
        self.totalMinor = totalMinor ?? priceMinor.flatMap { Int64(exactly: (resolvedVolume * Double($0)).rounded()) }
        guard (priceMinor == nil || self.totalMinor != nil),
              (totalMinor == nil || self.priceMinor != nil) else { return nil }
    }
}
