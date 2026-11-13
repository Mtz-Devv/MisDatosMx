import Foundation

/// Una bolsa de datos (ej. "0-0-0" Plan Base, "0-1-0" Datos Promocionales).
public struct BucketUsage: Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var consumedMB: Double
    public var totalMB: Double
    public var availableMB: Double

    public init(id: String, name: String, consumedMB: Double, totalMB: Double, availableMB: Double) {
        self.id = id
        self.name = name
        self.consumedMB = consumedMB
        self.totalMB = totalMB
        self.availableMB = availableMB
    }
}

/// Resultado de una consulta: suma de todas las bolsas + fecha de corte. Mapeo 1:1 de `UsageEntry.kt`.
public struct UsageEntry: Codable, Equatable, Sendable {
    public var timestampMillis: Int64
    public var consumedMB: Double
    public var totalMB: Double
    public var availableMB: Double
    public var daysLeft: Int
    public var cutoffDate: String
    public var planName: String
    public var buckets: [BucketUsage]
    public var updatedAt: String
    public var isCached: Bool
    /// Telcel cuenta 1 GB = 1000 MB; Bait, Movistar y AT&T, 1 GB = 1024 MB. Así coincide con su app oficial.
    public var mbPerGb: Int
    /// Plan sin límite: no hay total, así que no hay medidor que llenar.
    public var unlimited: Bool

    public init(
        timestampMillis: Int64, consumedMB: Double, totalMB: Double, availableMB: Double, daysLeft: Int,
        cutoffDate: String, planName: String, buckets: [BucketUsage], updatedAt: String,
        isCached: Bool = false, mbPerGb: Int = 1000, unlimited: Bool = false
    ) {
        self.timestampMillis = timestampMillis
        self.consumedMB = consumedMB
        self.totalMB = totalMB
        self.availableMB = availableMB
        self.daysLeft = daysLeft
        self.cutoffDate = cutoffDate
        self.planName = planName
        self.buckets = buckets
        self.updatedAt = updatedAt
        self.isCached = isCached
        self.mbPerGb = mbPerGb
        self.unlimited = unlimited
    }

    /// Hay algo que mostrar: un plan con total o uno ilimitado.
    public var hasPlan: Bool { totalMB > 0 || unlimited }
    public var hasPromo: Bool { buckets.count > 1 }
    public var remainingGB: Double { max(0, availableMB / Double(mbPerGb)) }
    public var totalGB: Double { totalMB / Double(mbPerGb) }

    /// "5.47 GB": lo mismo en el medidor y en la barra.
    public var remainingText: String { unlimited ? "Ilimitado" : Self.fmt("%.2f GB", remainingGB) }
    /// "15.0 GB"
    public var totalText: String { Self.fmt("%.1f GB", totalGB) }
    /// "libres de 15.0 GB" o "datos sin límite".
    public var subtitleText: String { unlimited ? "datos sin límite" : "libres de \(totalText)" }
    /// "● 9.50 GB (63%)"
    public var spentLine: String { unlimited ? "● Ilimitado" : "● \(spentShortText) (\(percentUsed)%)" }
    /// "● 608 MB/d"
    public var dailyLine: String { unlimited ? "● Sin límite" : "● \(dailyAllowanceText)" }

    public var usageRatio: Double { totalMB > 0 ? min(1, max(0, consumedMB / totalMB)) : 0 }
    public var percentUsed: Int { Int((usageRatio * 100).rounded()) }

    /// "28 de octubre" -> "28 oct"
    public var shortCutoffDate: String {
        cutoffDate.replacingOccurrences(
            of: #"\s+de\s+([a-záéíóú]{3})[a-záéíóú]*"#, with: " $1",
            options: [.regularExpression, .caseInsensitive]
        )
    }

    /// Datos disponibles por día hasta la fecha de corte.
    public var dailyAllowanceText: String {
        let dailyMB = max(0, availableMB) / Double(max(1, daysLeft))
        let perGb = Double(mbPerGb)
        return dailyMB >= perGb ? Self.fmt("%.2f GB/d", dailyMB / perGb) : Self.fmt("%.0f MB/d", dailyMB)
    }

    public var spentShortText: String {
        let perGb = Double(mbPerGb)
        return consumedMB < perGb ? Self.fmt("%.0f MB", consumedMB) : Self.fmt("%.2f GB", consumedMB / perGb)
    }

    public var daysLeftText: String { "\(daysLeft) \(daysLeft == 1 ? "día" : "días")" }

    /// Locale fijo a propósito: con es-ES "%.2f" daría "5,47" y el widget cambiaría según la región.
    static func fmt(_ pattern: String, _ value: Double) -> String {
        String(format: pattern, locale: Locale(identifier: "en_US_POSIX"), value)
    }

    public static let errorFallback = UsageEntry(
        timestampMillis: 0, consumedMB: 0, totalMB: 0, availableMB: 0, daysLeft: 0,
        cutoffDate: "Verificar cuenta", planName: "Sin conexión o credenciales",
        buckets: [], updatedAt: "--:--", isCached: true
    )

    /// Ejemplo para vistas previas y la galería de widgets (datos inventados).
    public static let sample = UsageEntry(
        timestampMillis: Int64(Date().timeIntervalSince1970 * 1000), consumedMB: 9500, totalMB: 15000,
        availableMB: 5474, daysLeft: 9, cutoffDate: "28 de octubre", planName: "Plan de ejemplo",
        buckets: [
            BucketUsage(id: "0-0-0", name: "Datos de mi plan", consumedMB: 9500, totalMB: 10000, availableMB: 474),
            BucketUsage(id: "0-1-0", name: "Datos Promocionales", consumedMB: 0, totalMB: 5000, availableMB: 5000),
        ],
        updatedAt: "10:09"
    )
}

/// Utilidades de fecha compartidas por los parsers (calendario gregoriano, zona del teléfono).
public enum DateUtil {
    public static let monthsES = ["enero", "febrero", "marzo", "abril", "mayo", "junio",
                                  "julio", "agosto", "septiembre", "octubre", "noviembre", "diciembre"]
    public static let shortMonthsES = ["ene", "feb", "mar", "abr", "may", "jun", "jul", "ago", "sep", "oct", "nov", "dic"]

    public static func calendar(_ zone: TimeZone) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = zone
        return c
    }

    public static func millis(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
    public static func date(millis: Int64) -> Date { Date(timeIntervalSince1970: Double(millis) / 1000) }

    /// "HH:mm"
    public static func time(_ date: Date, _ zone: TimeZone) -> String {
        let c = calendar(zone).dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    /// Medianoche (en `zone`) de la fecha y-m-d.
    public static func day(_ y: Int, _ m: Int, _ d: Int, _ zone: TimeZone) -> Date? {
        guard (1...12).contains(m), (1...31).contains(d) else { return nil }
        let comps = DateComponents(year: y, month: m, day: d)
        let cal = calendar(zone)
        guard let date = cal.date(from: comps), cal.component(.day, from: date) == d else { return nil }
        return date
    }

    public static func startOfDay(_ date: Date, _ zone: TimeZone) -> Date { calendar(zone).startOfDay(for: date) }

    /// "2026-11-01" o "2026-11-01T23:59:59…" -> medianoche de 2026-11-01 (solo la fecha).
    public static func parseISODay(_ s: String?, _ zone: TimeZone) -> Date? {
        guard let s, s.count >= 10 else { return nil }
        let parts = s.prefix(10).split(separator: "-")
        guard parts.count == 3, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) else { return nil }
        return day(y, m, d, zone)
    }

    /// Días enteros entre dos fechas (por día de calendario).
    public static func daysBetween(_ from: Date, _ to: Date, _ zone: TimeZone) -> Int {
        let cal = calendar(zone)
        return cal.dateComponents([.day], from: cal.startOfDay(for: from), to: cal.startOfDay(for: to)).day ?? 0
    }

    /// "28 de octubre"
    public static func longSpanish(_ date: Date, _ zone: TimeZone) -> String {
        let c = calendar(zone).dateComponents([.day, .month], from: date)
        return "\(c.day ?? 0) de \(monthsES[(c.month ?? 1) - 1])"
    }

    /// "25 oct"
    public static func shortSpanish(_ date: Date, _ zone: TimeZone) -> String {
        let c = calendar(zone).dateComponents([.day, .month], from: date)
        return "\(c.day ?? 0) \(shortMonthsES[(c.month ?? 1) - 1])"
    }
}
