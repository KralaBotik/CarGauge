public enum TripHistoryPages {
    /// A refreshed first page updates matching rows without dropping the
    /// trailing part of the already-visible history as page boundaries move.
    public static func merge(existing: [RecordedTrip], with page: [RecordedTrip]) -> [RecordedTrip] {
        var values = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for item in page { values[item.id] = item }
        return values.values.sorted { $0.id > $1.id }
    }
}
