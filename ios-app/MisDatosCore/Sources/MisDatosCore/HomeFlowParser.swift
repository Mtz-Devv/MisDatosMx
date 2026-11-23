import Foundation

/// Convierte la respuesta de `api/components/flow/home` (Wave B2F) en un `UsageEntry`.
/// Recorre todo el árbol, indexa los `config` por `id` y busca por nombre. Ver docs/telcel-api.md.
public enum HomeFlowParser {
    static let bucketPrefixes = [
        "tabs-plans-v2-plan-name-",
        "tabs-plans-v2-total-data-value-",
        "tabs-plans-v2-usage-chart-",
    ]
    static let defaultDaysLeft = 28

    public static func parse(_ data: Data, now: Date = Date(), zone: TimeZone = .current) throws -> UsageEntry {
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            throw CarrierError.carrier("Respuesta de Telcel no es JSON válido")
        }
        var byId: [String: [String: Any]] = [:]
        var suffixes: [String] = []
        var webSuffixes: [String] = []
        index(root, &byId, &suffixes, &webSuffixes)

        let active = suffixes.isEmpty ? webSuffixes : suffixes
        var ordered = active.sorted(by: naturalLess)
        if ordered.isEmpty { ordered = ["0-0-0", "web-0-0-0"] }
        let buckets = dropSupersededPromos(ordered.compactMap { parseBucket($0, byId) })
        if buckets.isEmpty {
            if let rootObj = root as? [String: Any],
               let msg = rootObj.str("message") ?? rootObj.str("error"), !msg.isEmpty {
                throw CarrierError.carrier(msg)
            }
            throw CarrierError.carrier("Respuesta sin bolsas de datos")
        }

        // Los días restantes vienen como texto ("Faltan 9 días") en la primera bolsa que lo tenga.
        let daysLeft = buckets.lazy.compactMap { daysFromCutoffMessage(byId["tabs-plans-v2-limited-cutoff-message-\($0.id)"]) }.first
            ?? defaultDaysLeft

        return UsageEntry(
            timestampMillis: DateUtil.millis(now),
            consumedMB: buckets.reduce(0) { $0 + $1.consumedMB },
            totalMB: buckets.reduce(0) { $0 + $1.totalMB },
            availableMB: buckets.reduce(0) { $0 + $1.availableMB },
            daysLeft: daysLeft,
            cutoffDate: byId["plan-details-row-template-col-2-0-0"]?.str("value")
                ?? byId["plan-details-row-template-col-2-web-0-0"]?.str("value") ?? "",
            planName: byId["text-plan-name"]?.str("value") ?? byId["plan-details-name"]?.str("value") ?? "Mi Telcel",
            buckets: buckets,
            updatedAt: DateUtil.time(now, zone)
        )
    }

    /// Al cambiar de plan a mitad de ciclo Telcel deja la promo anterior en 0 MB con su total original.
    /// Se descarta solo si hay otra promo activa; el plan base nunca se descarta.
    static func dropSupersededPromos(_ buckets: [BucketUsage]) -> [BucketUsage] {
        let isBase = { (b: BucketUsage) in b.id == "0-0-0" || b.id == "web-0-0-0" }
        let hasActivePromo = buckets.contains { !isBase($0) && $0.availableMB > 0 }
        return buckets.filter { isBase($0) || $0.availableMB > 0 || !hasActivePromo }
    }

    private static func index(_ node: Any, _ byId: inout [String: [String: Any]], _ suffixes: inout [String], _ webSuffixes: inout [String]) {
        if let obj = node as? [String: Any] {
            if let id = obj["id"] as? String, let config = obj["config"] as? [String: Any] {
                byId[id] = config
                for prefix in bucketPrefixes where id.hasPrefix(prefix) {
                    let raw = String(id.dropFirst(prefix.count))
                    if let (isWeb, sfx) = validSuffix(raw) {
                        if isWeb {
                            if !webSuffixes.contains(sfx) { webSuffixes.append(sfx) }
                        } else {
                            if !suffixes.contains(sfx) { suffixes.append(sfx) }
                        }
                    }
                    break
                }
            }
            // Orden estable para que el resultado no dependa del orden del diccionario.
            for key in obj.keys.sorted() { index(obj[key]!, &byId, &suffixes, &webSuffixes) }
        } else if let arr = node as? [Any] {
            for child in arr { index(child, &byId, &suffixes, &webSuffixes) }
        }
    }

    /// Acepta "0-0-0", "0-1-0", "web-0-0-0", etc. (segmentos numéricos separados por "-").
    private static func validSuffix(_ raw: String) -> (isWeb: Bool, suffix: String)? {
        let isWeb = raw.hasPrefix("web-")
        let body = isWeb ? String(raw.dropFirst(4)) : raw
        guard !body.isEmpty else { return nil }
        let parts = body.split(separator: "-", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCIIDigitChar) }) else { return nil }
        return (isWeb, raw)
    }

    /// nil si la bolsa está vacía (total y disponible en 0).
    private static func parseBucket(_ sfx: String, _ byId: [String: [String: Any]]) -> BucketUsage? {
        func cfg(_ name: String) -> [String: Any]? { byId["tabs-plans-v2-\(name)-\(sfx)"] }

        // Respaldo: la gráfica trae usado/disponible en KB cuando no vienen los textos.
        let chart = cfg("usage-chart")?.arr("data")
        let usedKB = chartValue(chart, "used")
        let availKB = chartValue(chart, "available")

        let used = toMB(cfg("used-data-value"), cfg("used-data-unit")) ?? usedKB.map { $0 / 1024 } ?? 0
        let total = toMB(cfg("total-data-value"), cfg("total-data-unit"))
            ?? ((usedKB != nil && availKB != nil) ? (usedKB! + availKB!) / 1024 : 0)
        let available = toMB(cfg("available-data-value"), cfg("available-data-unit")) ?? max(0, total - used)

        if total <= 0 && available <= 0 { return nil }
        return BucketUsage(id: sfx, name: cfg("plan-name")?.str("value") ?? sfx, consumedMB: used, totalMB: total, availableMB: available)
    }

    private static func chartValue(_ chart: [Any]?, _ key: String) -> Double? {
        guard let item = chart?.compactMap({ $0 as? [String: Any] }).first(where: { $0.str("key") == key }) else { return nil }
        return item.num("value")
    }

    private static func toMB(_ valueCfg: [String: Any]?, _ unitCfg: [String: Any]?) -> Double? {
        guard let n = valueCfg?.num("value") else { return nil }
        switch (unitCfg?.str("value") ?? "MB").uppercased() {
        case "GB": return n * 1000
        case "KB": return n / 1024
        default: return n
        }
    }

    private static func daysFromCutoffMessage(_ cfg: [String: Any]?) -> Int? {
        guard let segments = cfg?.arr("segments") else { return nil }
        let text = segments.map { ($0 as? [String: Any])?.str("text") ?? "" }.joined()
        return text.firstMatch(#"(\d+)"#).flatMap(Int.init)
    }

    /// Orden "natural": 0-1-0 antes que 0-10-0.
    static func naturalLess(_ a: String, _ b: String) -> Bool {
        let pa = a.split(separator: "-").map { Int($0) ?? 0 }
        let pb = b.split(separator: "-").map { Int($0) ?? 0 }
        for i in 0..<min(pa.count, pb.count) where pa[i] != pb[i] { return pa[i] < pb[i] }
        return pa.count < pb.count
    }
}
