import Foundation

/// Paired sRGB colours for the light and dark instrument surfaces.
public enum CoolantTint: String, Codable, Hashable, CaseIterable, Sendable {
    case indigo, blue, teal, green, turquoise, amber, orange, red, pink, violet

    public func rgb(dark: Bool) -> Int {
        switch self {
        case .indigo: dark ? 0xADB7FF : 0x3A46A4
        case .blue: dark ? 0x83CCFF : 0x125B91
        case .teal: dark ? 0x67DCEF : 0x016471
        case .green: dark ? 0xA1DE89 : 0x346321
        case .turquoise: dark ? 0x77E2CC : 0x066453
        case .amber: dark ? 0xFFD379 : 0x805000
        case .orange: dark ? 0xFFB36A : 0x994000
        case .red: dark ? 0xFF9292 : 0xAF252A
        case .pink: dark ? 0xFFA8D4 : 0x9B2061
        case .violet: dark ? 0xCEA9FF : 0x6935A1
        }
    }
}

/// A resolved snapshot travels with the sample. No preference reads in the extension.
public struct CoolantBadge: Codable, Hashable, Sendable {
    public var emoji: String
    public var title: String
    public var shortTitle: String
    public var tint: CoolantTint

    public init(_ emoji: String, _ title: String, _ tint: CoolantTint, shortTitle: String = "") {
        self.emoji = emoji
        self.title = title
        self.shortTitle = shortTitle
        self.tint = tint
    }

    public var compactTitle: String { shortTitle.isEmpty ? title : shortTitle }

    public static let warning = Self("⚠️", "Высокая температура", .orange)
    public static let critical = Self("🚨", "Перегрев", .red)

    public static func isEmoji(_ text: String) -> Bool {
        guard text.utf8.count <= 64, text.count == 1, let first = text.unicodeScalars.first,
              first.properties.isEmoji else { return false }
        if first.isASCII { return text.unicodeScalars.contains("\u{20e3}") }
        return first.properties.isEmojiPresentation || text.unicodeScalars.contains("\u{fe0f}")
    }

    public var isValid: Bool {
        func validText(_ string: String, limit: Int) -> Bool {
            !string.isEmpty && string.count <= limit && string.utf8.count <= limit * 4 &&
            string == string.trimmingCharacters(in: .whitespacesAndNewlines) &&
            !string.unicodeScalars.contains { $0.properties.generalCategory == .control || $0.properties.isBidiControl }
        }
        return Self.isEmoji(emoji) && validText(title, limit: 60) && validText(compactTitle, limit: 20)
    }

    /// The actual monitor always wins, including during its recovery hysteresis.
    public static func resolve(_ candidate: Self?, temperature: Int?, alert: ThermalLevel) -> Self? {
        guard let temperature, CoolantScale.domain.contains(temperature) else { return nil }
        switch alert {
        case .critical: return .critical
        case .warning: return .warning
        case .normal:
            if let candidate, candidate.isValid { return candidate }
            return CoolantScale.standard.band(at: temperature).badge
        }
    }
}

public struct CoolantScale: Equatable, Codable, Sendable {
    public struct Band: Codable, Equatable, Sendable {
        public var lower: Int
        public var badge: CoolantBadge
        public init(_ lower: Int, _ badge: CoolantBadge) { self.lower = lower; self.badge = badge }
    }

    // Mode 01 PID 05: unsigned byte minus 40. Only the next lower edge
    // defines the previous upper edge, so neither overlaps nor holes exist.
    public static let domain = -40...215
    public static let standard = CoolantScale([
        Band(-40, .init("🥶", "Замёрзла", .indigo)),
        Band(0, .init("🧊", "Холодная", .blue)),
        Band(20, .init("☕", "Прогреваемся", .amber)),
        Band(40, .init("🐢", "Потихоньку", .green)),
        Band(60, .init("🚗", "До 3000 об/мин", .teal)),
        Band(80, .init("😎", "Рабочая температура", .turquoise)),
        Band(105, .warning), Band(115, .critical)
    ])!

    public let bands: [Band]
    public init?(_ bands: [Band]) {
        guard (1...32).contains(bands.count), bands.first?.lower == Self.domain.lowerBound,
              bands.allSatisfy({ Self.domain.contains($0.lower) && $0.badge.isValid }),
              zip(bands, bands.dropFirst()).allSatisfy({ $0.lower < $1.lower }) else { return nil }
        self.bands = bands
    }

    public init(from decoder: Decoder) throws {
        let data = try decoder.singleValueContainer()
        guard let scale = Self(try data.decode([Band].self)) else {
            throw DecodingError.dataCorruptedError(in: data, debugDescription: "Invalid temperature scale")
        }
        self = scale
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(bands)
    }

    public func band(at value: Int) -> Band {
        bands.last { $0.lower <= value } ?? bands[0]
    }

    public func upper(at index: Int) -> Int {
        index + 1 < bands.count ? bands[index + 1].lower - 1 : Self.domain.upperBound
    }

    public func editingRange(at index: Int) -> ClosedRange<Int> {
        index == 0 ? -40 ... -40 : (bands[index - 1].lower + 1)...upper(at: index)
    }

    public func editing(_ index: Int, with value: Band) -> Self? {
        guard bands.indices.contains(index) else { return nil }
        var copy = bands
        copy[index] = value
        return Self(copy)
    }

    public func inserting(_ value: Band) -> Self? {
        Self((bands + [value]).sorted { $0.lower < $1.lower })
    }

    public func removing(_ index: Int) -> Self? {
        guard bands.indices.contains(index), bands.count > 1 else { return nil }
        var copy = bands
        copy.remove(at: index)
        copy[0].lower = Self.domain.lowerBound
        return Self(copy)
    }

    private static let key = "carGauge.coolantScale.v1"
    public static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key) else { return .standard }
        return (try? JSONDecoder().decode(Self.self, from: data)) ?? .standard
    }
    public func save(to defaults: UserDefaults = .standard) throws {
        defaults.set(try JSONEncoder().encode(self), forKey: Self.key)
    }
}

/// Cross ascending edges immediately. A one-degree dip at a boundary
/// retains the warmer band until the next lower degree. Gaps reset only the
/// presentation latch. OverheatMonitor independently owns the safety latch.
public struct CoolantDisplay: Sendable {
    private var previous: CoolantScale.Band?
    private var time: Date?
    public init() {}

    public mutating func update(_ reading: Reading?, at now: Date, scale: CoolantScale,
                                alert: ThermalLevel) -> CoolantBadge? {
        guard let reading, reading.isFresh(at: now), let value = Int(exactly: reading.value),
              CoolantScale.domain.contains(value) else {
            self = Self()
            return nil
        }
        var band = scale.band(at: value)
        if let time, reading.timestamp >= time, reading.timestamp.timeIntervalSince(time) < 5,
           let previous, previous.lower == value + 1, scale.band(at: previous.lower) == previous {
            band = previous
        }
        self.previous = band
        self.time = reading.timestamp
        return CoolantBadge.resolve(band.badge, temperature: value, alert: alert)
    }
}
