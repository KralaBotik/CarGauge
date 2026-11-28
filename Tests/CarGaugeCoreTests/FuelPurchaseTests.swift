import CarGaugeCore
import Testing

@Test func purchaseCalculatesFromAnyTwoInputs() throws {
    #expect(FuelPurchase(litres: 30, priceMinor: 7000, totalMinor: nil)?.totalMinor == 210000)
    #expect(FuelPurchase(litres: 30, priceMinor: nil, totalMinor: 210000)?.priceMinor == 7000)
    #expect(FuelPurchase(litres: nil, priceMinor: 7000, totalMinor: 210000)?.litres == 30)
    #expect(FuelPurchase(litres: 30, priceMinor: nil, totalMinor: nil)?.totalMinor == nil)
    #expect(FuelPurchase(litres: nil, priceMinor: 0, totalMinor: 210000) == nil)
    #expect(FuelPurchase(litres: .nan, priceMinor: 7000, totalMinor: nil) == nil)
    #expect(FuelPurchase(litres: 30, priceMinor: .max, totalMinor: nil) == nil)
}
