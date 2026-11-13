import Foundation

/// Una foto del consumo en un momento: con varias se calcula el ritmo real de gasto.
public struct UsageSample: Codable, Equatable, Sendable {
    public var timestampMillis: Int64
    public var consumedMB: Double
    public init(timestampMillis: Int64, consumedMB: Double) {
        self.timestampMillis = timestampMillis
        self.consumedMB = consumedMB
    }
}

/// Respuesta a "¿me alcanzan los datos hasta el corte?".
public enum Forecast: Equatable, Sendable {
    /// A este ritmo sobran datos al llegar al corte.
    case enough
    /// A este ritmo se acaban ese día (antes del corte).
    case runsOut(Date)
    /// No hay datos suficientes para estimar.
    case unknown

    public var runsOut: Bool { if case .runsOut = self { return true } else { return false } }
}

/// Pronóstico de consumo. Prefiere el ritmo REAL medido con el historial; si no hay suficiente,
/// lo estima suponiendo un ciclo de 30 días.
public enum Forecaster {
    public static let defaultCycleDays = 30
    static let maxRateWindowDays = 7.0
    static let minHistoryHours = 20.0
    /// Sin historial, el ritmo de los primeros días del ciclo engaña.
    static let minElapsedDays = 3
    /// Holgura: si se acabaría a menos de esto antes del corte, no se alarma.
    static let toleranceDays = 2.0

    public static func forecast(_ entry: UsageEntry, history: [UsageSample], now: Date = Date(), zone: TimeZone = .current) -> Forecast {
        guard entry.totalMB > 0 else { return .unknown }
        guard let rate = measuredRate(entry, history: history, now: now) ?? estimatedRate(entry) else { return .unknown }
        if rate <= 0 { return .enough }

        let daysToEmpty = max(0, entry.availableMB) / rate
        if daysToEmpty >= Double(entry.daysLeft) - toleranceDays { return .enough }
        let today = DateUtil.startOfDay(now, zone)
        let date = DateUtil.calendar(zone).date(byAdding: .day, value: Int(daysToEmpty.rounded(.down)), to: today) ?? today
        return .runsOut(date)
    }

    /// MB/día según los últimos 7 días de historial. Si el consumo "baja", empezó un ciclo nuevo:
    /// se descartan las muestras de antes del reinicio.
    static func measuredRate(_ entry: UsageEntry, history: [UsageSample], now: Date) -> Double? {
        let nowMs = DateUtil.millis(now)
        let windowStart = nowMs - Int64(maxRateWindowDays * 86_400_000)
        let sorted = history.filter { $0.timestampMillis >= windowStart && $0.timestampMillis < nowMs }
            .sorted { $0.timestampMillis < $1.timestampMillis }
        // takeLastWhile: muestras finales con consumo <= al actual.
        var sameCycle: [UsageSample] = []
        for s in sorted.reversed() {
            guard s.consumedMB <= entry.consumedMB else { break }
            sameCycle.insert(s, at: 0)
        }
        guard let oldest = sameCycle.first else { return nil }
        let hours = Double((nowMs - oldest.timestampMillis) / 3_600_000) // horas enteras, como Duration.toHours()
        if hours < minHistoryHours { return nil }
        return (entry.consumedMB - oldest.consumedMB) / (hours / 24)
    }

    /// Sin historial: consumo total / días transcurridos del ciclo (supone 30 días).
    static func estimatedRate(_ entry: UsageEntry) -> Double? {
        let elapsed = defaultCycleDays - entry.daysLeft
        if elapsed < minElapsedDays { return nil }
        return entry.consumedMB / Double(elapsed)
    }
}

/// Cómo mostrar la hora de la última consulta y cuándo un dato ya es "viejo".
public enum Freshness {
    /// Más de 3 h sin actualizar: el widget lo avisa.
    public static let staleAfter: TimeInterval = 3 * 3600

    public static func isStale(_ timestampMillis: Int64, now: Date = Date()) -> Bool {
        timestampMillis > 0 && Double(DateUtil.millis(now) - timestampMillis) / 1000 > staleAfter
    }

    /// "hoy 10:09", "ayer 22:15" o "18 oct 10:09".
    public static func label(_ timestampMillis: Int64, now: Date = Date(), zone: TimeZone = .current) -> String {
        guard timestampMillis > 0 else { return "--:--" }
        let then = DateUtil.date(millis: timestampMillis)
        let days = DateUtil.daysBetween(then, now, zone)
        let time = DateUtil.time(then, zone)
        switch days {
        case 0: return "hoy \(time)"
        case 1: return "ayer \(time)"
        default: return "\(DateUtil.shortSpanish(then, zone)) \(time)"
        }
    }
}

/// Pie del widget: pronóstico + hora, o aviso de dato viejo (con la razón, si se sabe).
public enum StatusLine {
    public static func of(_ entry: UsageEntry, forecast: Forecast, now: Date = Date(), zone: TimeZone = .current, lastError: String? = nil) -> String {
        let time = Freshness.label(entry.timestampMillis, now: now, zone: zone)
        if entry.timestampMillis <= 0 { return lastError ?? entry.planName }
        if Freshness.isStale(entry.timestampMillis, now: now) {
            if let lastError { return "☁ \(time) · \(lastError)" }
            return "☁ Sin actualizar desde \(time)"
        }
        switch forecast {
        case .enough: return "✓ Te alcanza · \(time)"
        case let .runsOut(date): return "⚠ Se acaba ~\(DateUtil.shortSpanish(date, zone)) · \(time)"
        case .unknown: return time
        }
    }
}

/// ¿Avisar que quedan pocos datos? Menos de 1 GB o menos del 10% del total.
public enum LowData {
    public static func isLow(_ entry: UsageEntry) -> Bool {
        entry.totalMB > 0 && (entry.availableMB < Double(entry.mbPerGb) || entry.availableMB < entry.totalMB * 0.10)
    }
}

/// MB gastados en un día.
public struct DayUsage: Equatable, Identifiable, Sendable {
    public var date: Date
    public var consumedMB: Double
    public var id: Date { date }
}

/// Convierte las fotos del consumo ACUMULADO del ciclo en consumo POR DÍA, para la gráfica.
public enum DailyUsage {
    public static func fromSamples(_ samples: [UsageSample], today: Date = Date(), zone: TimeZone = .current, days: Int = 14) -> [DayUsage] {
        let cal = DateUtil.calendar(zone)
        // Última foto de cada día.
        var lastOfDay: [Date: Double] = [:]
        for s in samples.sorted(by: { $0.timestampMillis < $1.timestampMillis }) {
            lastOfDay[cal.startOfDay(for: DateUtil.date(millis: s.timestampMillis))] = s.consumedMB
        }
        let todayStart = cal.startOfDay(for: today)
        return stride(from: days - 1, through: 0, by: -1).map { back in
            let date = cal.date(byAdding: .day, value: -back, to: todayStart)!
            let todayTotal = lastOfDay[date]
            let previous = lastOfDay.filter { $0.key < date }.max { $0.key < $1.key }?.value
            let used: Double
            if let todayTotal, let previous {
                used = todayTotal < previous ? todayTotal : todayTotal - previous
            } else {
                used = 0
            }
            return DayUsage(date: date, consumedMB: used)
        }
    }
}
