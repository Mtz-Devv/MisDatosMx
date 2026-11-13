import Foundation

/// Mi Bait (red Altán, plataforma Ordenaris). Una sola consulta GET por número: no hay login.
/// Ver docs/carriers-api.md §1.
public struct BaitClient: UsageProvider {
    public static let serviceKeyName = "bait_service_key"
    /// Llave pública del sitio mibait.com (viene en su JavaScript); no da acceso a tu cuenta.
    static let ordServiceKey = "57bfb26735aa4ec3a1baafa864006d7d"

    let baseURL: URL
    let http: HTTPClient
    let keys: KeyCache
    let clock: @Sendable () -> Date

    public init(baseURL: URL = URL(string: "https://mibait.com")!, http: HTTPClient = URLSessionHTTPClient(),
                keys: KeyCache = InMemoryKeyCache(), clock: @escaping @Sendable () -> Date = { Date() }) {
        self.baseURL = baseURL
        self.http = http
        self.keys = keys
        self.clock = clock
    }

    public func fetchUsage(phone rawPhone: String, password: String?) async throws -> UsageEntry {
        let phone = Phone.normalize(rawPhone)
        guard phone.count == 10 else { throw CarrierError.carrier("Configura un número Bait a 10 dígitos") }

        let known = keys.get(Self.serviceKeyName) ?? Self.ordServiceKey
        do {
            return try await query(phone, known)
        } catch let error as CarrierError where !error.isRetryable {
            // ¿Bait rotó su llave? Se lee la actual de su JavaScript y se reintenta UNA vez.
            guard let fresh = try? await fetchServiceKey(), fresh != known else { throw error }
            let entry = try await query(phone, fresh)
            keys.put(Self.serviceKeyName, fresh)
            return entry
        }
    }

    private func query(_ phone: String, _ serviceKey: String) async throws -> UsageEntry {
        let url = baseURL.appendingPathComponent("api/core/q/dn").appendingPathComponent(phone)
            .appendingPathComponent("get/consumption")
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(serviceKey, forHTTPHeaderField: "x-ord-service")
        let resp = try await http.send(request)
        if resp.status != 200 && resp.body.isEmpty { throw CarrierError.carrier("Bait respondió HTTP \(resp.status)") }
        return try BaitParser.parse(resp.body, now: clock())
    }

    /// mibait.com -> main.<hash>.js -> xOrdService:"<32 hex>"
    private func fetchServiceKey() async throws -> String? {
        let html = try await http.send(URLRequest(url: baseURL))
        guard html.status == 200, let script = html.text.firstMatch(#"src="(main\.[a-f0-9]+\.js)""#) else { return nil }
        let js = try await http.send(URLRequest(url: baseURL.appendingPathComponent(script)))
        guard js.status == 200 else { return nil }
        return js.text.firstMatch(#"xOrdService:"([a-f0-9]{32})""#)
    }
}

/// Suma las bolsas de Bait: BestEffort + Throttling = plan base; Benefits = promos vigentes.
/// La vigencia es la fecha de vencimiento más lejana.
public enum BaitParser {
    static let mbPerGb = 1024

    public static func parse(_ data: Data, now: Date = Date(), zone: TimeZone = .current) throws -> UsageEntry {
        guard let root = JSON.object(data) else { throw CarrierError.carrier("Respuesta de Bait no es JSON válido") }
        guard root.bool("success") == true, let items = root.arr("data") else {
            throw CarrierError.carrier(root.str("message") ?? "Respuesta de Mi Bait sin datos de consumo")
        }
        let today = DateUtil.startOfDay(now, zone)
        var buckets: [BucketUsage] = []
        var latest: Date?
        func track(_ d: Date?) { if let d, latest.map({ d > $0 }) ?? true { latest = d } }

        let objects = items.compactMap { $0 as? [String: Any] }
        for item in objects {
            let type = item.str("type")
            switch type {
            case "BestEffort", "Throttling":
                let resume = item.obj("resume") ?? [:]
                let total = resume.num("total") ?? 0
                let available = resume.num("unused") ?? 0
                if total > 0 || available > 0 {
                    track(DateUtil.parseISODay(resume.str("expire_date"), zone))
                    buckets.append(BucketUsage(
                        id: type!, name: type == "BestEffort" ? "Velocidad normal" : "Velocidad reducida",
                        consumedMB: max(0, total - available), totalMB: total, availableMB: available
                    ))
                }
            case "Benefits":
                var total = 0.0, available = 0.0
                for offer in (item.arr("offers_detail") ?? []).compactMap({ $0 as? [String: Any] }) {
                    let expire = DateUtil.parseISODay(offer.str("expire_date"), zone)
                    if expire == nil || expire! >= today {
                        total += offer.num("total") ?? 0
                        available += offer.num("unused") ?? 0
                        track(expire)
                    }
                }
                if total > 0 || available > 0 {
                    buckets.append(BucketUsage(id: "Benefits", name: "Beneficios", consumedMB: max(0, total - available),
                                               totalMB: total, availableMB: available))
                }
            default: break
            }
        }
        if buckets.isEmpty { throw CarrierError.carrier("Sin bolsas de datos activas en la línea Bait") }

        let unlimited = objects.contains {
            $0.str("category") == "Data" && !["Unkown", "SocialMedia"].contains($0.str("type") ?? "") && $0.bool("unlimited") == true
        }
        return UsageEntry(
            timestampMillis: DateUtil.millis(now),
            consumedMB: buckets.reduce(0) { $0 + $1.consumedMB },
            totalMB: buckets.reduce(0) { $0 + $1.totalMB },
            availableMB: buckets.reduce(0) { $0 + $1.availableMB },
            daysLeft: latest.map { max(0, DateUtil.daysBetween(today, $0, zone)) } ?? 0,
            cutoffDate: latest.map { DateUtil.longSpanish($0, zone) } ?? "",
            planName: unlimited ? "Bait Ilimitado" : "Mi Bait",
            buckets: buckets,
            updatedAt: DateUtil.time(now, zone),
            mbPerGb: mbPerGb
        )
    }
}
