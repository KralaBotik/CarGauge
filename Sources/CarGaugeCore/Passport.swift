import Foundation

/// A description of this archive. Never used as engine limits, as a diagnostic
/// decision, or as an input to polling, calibration or the live driver display.
public struct PassportReport: Sendable {
    public let series: [PassportSeries]
    public let tripCount: Int
    public let excludedTrips: Int
    /// Previously reported codes with no recorded disappearance. Not a current scan.
    public let activeCodes: [String]
}

public enum PassportMetric: String, CaseIterable, Sendable {
    case coolant, idleSpeed, idleSpread, shortTrim, longTrim, manifold
    case intake, oxygen1, oxygen2, load, adapterVoltage, ecuVoltage, idleFuel, warmup

    public var title: String {
        switch self {
        case .coolant: "Температура ОЖ"
        case .idleSpeed: "Обороты на холостом ходу"
        case .idleSpread: "Колебания оборотов"
        case .shortTrim: "Краткосрочная коррекция"
        case .longTrim: "Долгосрочная коррекция"
        case .manifold: "Давление во впуске"
        case .intake: "Температура впуска"
        case .oxygen1: "Датчик кислорода B1S1"
        case .oxygen2: "Датчик кислорода B1S2"
        case .load: "Нагрузка двигателя"
        case .adapterVoltage: "Питание адаптера"
        case .ecuVoltage: "Питание ЭБУ"
        case .idleFuel: "Расход на холостом ходу"
        case .warmup: "Нагрев ОЖ с 40 до 70 °C"
        }
    }

    public var unit: String {
        switch self {
        case .coolant, .intake: "°C"
        case .idleSpeed, .idleSpread: "об/мин"
        case .shortTrim, .longTrim, .load: "%"
        case .manifold: "кПа"
        case .oxygen1, .oxygen2, .adapterVoltage, .ecuVoltage: "В"
        case .idleFuel: "л/ч"
        case .warmup: "мин"
        }
    }

    public var digits: Int {
        switch self {
        case .idleFuel, .oxygen1, .oxygen2: 2
        case .adapterVoltage, .ecuVoltage, .shortTrim, .longTrim, .load, .warmup: 1
        default: 0
        }
    }

    public var note: String {
        switch self {
        case .coolant: "Сравниваем ОЖ после прогрева. Сверьте скорость, нагрузку, погоду и работу отопителя. Температура масла неизвестна."
        case .idleSpeed: "Сравните обороты после прогрева на стоянке при одинаковой нагрузке. Учтите работу кондиционера."
        case .idleSpread: "Разница 90-го и 10-го процентилей оборотов на стоянке. Проверьте, повторяется ли разброс без изменения нагрузки."
        case .shortTrim, .longTrim: "Сравнивайте обе коррекции только при замкнутом регулировании смеси. Сверьте давление во впуске и ошибки ЭБУ."
        case .manifold: "Сопоставьте давление с оборотами, нагрузкой, высотой местности и коррекциями смеси."
        case .intake: "Учитывайте температуру воздуха и недавнюю стоянку. Впуск может нагреваться от двигателя."
        case .oxygen1, .oxygen2: "Медиана редких отсчётов при замкнутом регулировании. Частоты недостаточно для оценки отклика датчика и эффективности катализатора."
        case .load: "Посмотрите на скорость и обороты. На нагрузку влияют уклон дороги и работа дополнительного оборудования."
        case .adapterVoltage: "Это показания адаптера. Сравните с мультиметром на клеммах в тех же условиях."
        case .ecuVoltage: "Напряжение в блоке управления. Сопоставьте с электрической нагрузкой и проверкой мультиметром."
        case .idleFuel: "Оценка Speed Density по сопоставимым кадрам холостого хода с одинаковой калибровкой. Сверьте коррекции и давление во впуске."
        case .warmup: "Учитываются только полностью записанные переходы с 40 до 70 °C. Сравните погоду, движение и отопление. Это часть прогрева."
        }
    }

    var descriptive: Bool {
        switch self {
        case .oxygen1, .oxygen2, .intake, .idleFuel, .warmup: true
        default: false
        }
    }

    // Statistical deadbands in displayed units, never Hyundai specifications.
    var deadband: Double {
        switch self {
        case .coolant: 4
        case .intake: 8
        case .idleSpeed, .idleSpread: 60
        case .shortTrim, .longTrim, .manifold: 5
        case .oxygen1, .oxygen2: 0.1
        case .load: 10
        case .adapterVoltage, .ecuVoltage: 0.4
        case .idleFuel: 0.15
        case .warmup: 1
        }
    }
}

public enum PassportState: String, Sendable {
    case learning, reference, watch, deviation, recovered, inactive
    public var title: String {
        switch self {
        case .inactive: "Нужны новые данные"
        case .learning: "Накопление"
        case .reference: "В своём диапазоне"
        case .watch: "Наблюдение"
        case .deviation: "Отклонение"
        case .recovered: "Восстановление"
        }
    }
}

public struct PassportSeries: Identifiable, Sendable {
    public let id: String
    public let metric: PassportMetric
    public let context: String
    public let state: PassportState
    public let center: Double?
    public let lower: Double?
    public let upper: Double?
    public let points: [PassportPoint]
    public let trends: [PassportTrend]
    public internal(set) var related: [String]
    public let explanation: String
    public let recommendation: String
    public let observationOnly: Bool
    let pendingReversal: Bool
}

public struct PassportPoint: Identifiable, Sendable {
    /// Trip ID. Exactly one summary per trip and comparable regime.
    public let id: Int64
    public let date: Date
    public let value: Double
    public let count: Int
    public let state: PassportState
    public let excluded: Bool
}

public struct PassportTrend: Identifiable, Sendable {
    /// Rolling window length, in days.
    public let id: Int
    public let current: Double?
    public let previous: Double?
    public let count: Int
    public let previousCount: Int
}
