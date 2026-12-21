import Testing
@testable import CarGaugeCore

@Test func tripChartScaleAndLabelsFitLateStartAndLongStops() {
    let values = [50.0, 75, 74, 87, 82]
    let points = values.enumerated().map {
        TripPlot.Point(id: Int64($0.offset), time: Double($0.offset), value: $0.element, segment: 1)
    }
    let chart = TripChartSeries(points, coolant: true)
    #expect(chart.domain == 45...90)
    #expect(chart.line.first?.value == 50 && chart.line.last?.value == 82 && chart.peak == 87)
    let steady = TripChartSeries(Array(points[1...2]), coolant: true)
    #expect(steady.domain.upperBound - steady.domain.lowerBound >= 20)
    let ticks = TripChartSeries.timeTicks(seconds: 3467, compact: false)
    #expect(ticks.map(TripChartSeries.timeLabel) == ["0:00", "28:53", "57:47"])
    #expect(TripChartSeries.timeTicks(seconds: 3782, compact: true).map(TripChartSeries.timeLabel) == ["0:00", "1:03:02"])
    #expect(TripChartSeries.timeTicks(seconds: 0.1, compact: false) == [0])
}

@Test func tripChartRetainsPeaksAndDoesNotInspectAcrossGaps() {
    let points = (0..<3900).map { i in
        let value = i == 11 ? 111.0 : i == 12 ? 41.0 : 79.0
        let segment = i < 145 ? 1 : i == 145 ? 2 : 3
        return TripPlot.Point(id: Int64(i), time: Double(i), value: value, segment: segment)
    }
    let chart = TripChartSeries(points, coolant: true)
    let ids = chart.line.map(\.id)
    #expect(ids.count <= 490)
    #expect(ids == Array(Set(ids)).sorted())
    #expect(Set([0, 11, 12, 144, 145, 146, 3899]).isSubset(of: Set(ids)))
    #expect(chart.singletons == [145] && chart.breaks == 2 && chart.peak == 111)
    #expect(chart.measurement(at: 145, tolerance: 3) == 79)
    #expect(chart.measurement(at: 145.4, tolerance: 3) == nil)
    #expect(chart.measurement(at: 10.9, tolerance: 3) == 111)
    #expect(chart.measurement(at: 3900, tolerance: 3) == nil)
}
