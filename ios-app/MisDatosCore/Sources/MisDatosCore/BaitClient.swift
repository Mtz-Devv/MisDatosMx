import Foundation

/// Mi Bait (red Altán, plataforma Ordenaris).
/// Desde nov 2026 Bait cerró `/api/core/q/dn/{phone}/get/consumption` sin sesión (exige token privado).
/// Ahora se consulta igual que mibait.com: login -> consumoV3 (con `ordServicio`) -> logout en `finally`.
/// Ver docs/carriers-api.md §1.3.
public struct BaitClient: UsageProvider {
    public static let serviceKeyName = "bait_ordenaris_key"
    /// Llave pública `ordenarisKey` del sitio mibait.com (viene en su JavaScript); no da acceso a tu cuenta.
    static let ordenarisKey = "d1adeb1327644c339671f7bc9f3e0789"
    static let mobileUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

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
        guard let password, !password.isEmpty else {
            throw CarrierError.invalidCredentials("Edita la línea y agrega tu contraseña de Mi Bait")
        }

        let accessToken = try await login(phone: phone, password: password)
        let result: Result<UsageEntry, Error>
        do {
            result = .success(try await queryWithFreshKey(accessToken: accessToken))
        } catch {
            result = .failure(error)
        }
        // Siempre cerrar sesión al terminar (errores de logout se ignoran).
        try? await logout(accessToken: accessToken)
        return try result.get()
    }

    private func login(phone: String, password: String) async throws -> String {
        let url = baseURL.appendingPathComponent("conn/page/api/bait/api/aplicacion/acceso")
        var req = baseRequest(url: url, refererPath: "login")
        req.httpMethod = "POST"
        req.httpBody = JSON.data(["operacion": "login", "numero": phone, "pass": password])
        let resp = try await http.send(req)
        guard let root = JSON.object(resp.body) else {
            throw CarrierError.carrier("Bait respondió HTTP \(resp.status) al iniciar sesión")
        }
        guard root.bool("success") == true, let access = root.str("access"), !access.isEmpty else {
            let msg = root.str("mensaje") ?? root.str("message") ?? "Número o contraseña de Mi Bait incorrectos"
            throw CarrierError.invalidCredentials(msg)
        }
        return access
    }

    private func queryWithFreshKey(accessToken: String) async throws -> UsageEntry {
        let known = keys.get(Self.serviceKeyName) ?? Self.ordenarisKey
        do {
            return try await query(accessToken: accessToken, serviceKey: known)
        } catch let error as CarrierError where !error.isRetryable {
            // ¿Bait rotó su llave `ordenarisKey`? Se lee la actual de su JavaScript y se reintenta UNA vez.
            guard let fresh = try? await fetchOrdenarisKey(), fresh != known else { throw error }
            let entry = try await query(accessToken: accessToken, serviceKey: fresh)
            keys.put(Self.serviceKeyName, fresh)
            return entry
        }
    }

    private func query(accessToken: String, serviceKey: String) async throws -> UsageEntry {
        let url = baseURL.appendingPathComponent("conn/page/api/app/consumoV3")
        var req = baseRequest(url: url, refererPath: "home")
        req.httpMethod = "POST"
        req.setValue(serviceKey, forHTTPHeaderField: "ordServicio")
        req.httpBody = JSON.data(["access": accessToken])
        let resp = try await http.send(req)
        if resp.status != 200 && resp.body.isEmpty { throw CarrierError.carrier("Bait respondió HTTP \(resp.status)") }
        return try BaitParser.parse(resp.body, now: clock())
    }

    private func logout(accessToken: String) async throws {
        let url = baseURL.appendingPathComponent("conn/page/api/bait/api/aplicacion/acceso")
        var req = baseRequest(url: url, refererPath: "home")
        req.httpMethod = "POST"
        req.httpBody = JSON.data(["operacion": "logout", "access": accessToken])
        _ = try await http.send(req)
    }

    private func baseRequest(url: URL, refererPath: String) -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(Self.mobileUA, forHTTPHeaderField: "User-Agent")
        if let scheme = baseURL.scheme, let host = baseURL.host {
            let origin = "\(scheme)://\(host)"
            req.setValue(origin, forHTTPHeaderField: "Origin")
            req.setValue("\(origin)/\(refererPath)", forHTTPHeaderField: "Referer")
        }
        return req
    }

    /// mibait.com -> main.<hash>.js -> ordenarisKey:"<32 hex>"
    private func fetchOrdenarisKey() async throws -> String? {
        var htmlReq = URLRequest(url: baseURL)
        htmlReq.setValue(Self.mobileUA, forHTTPHeaderField: "User-Agent")
        let html = try await http.send(htmlReq)
        guard html.status == 200, let script = html.text.firstMatch(#"src="(main\.[a-f0-9]+\.js)""#) else { return nil }
        var jsReq = URLRequest(url: baseURL.appendingPathComponent(script))
        jsReq.setValue(Self.mobileUA, forHTTPHeaderField: "User-Agent")
        let js = try await http.send(jsReq)
        guard js.status == 200 else { return nil }
        return js.text.firstMatch(#"ordenarisKey:"([a-f0-9]{32})""#)
    }
}

/// Suma las bolsas de Bait: BestEffort + Throttling = plan base; Benefits = promos vigentes.
/// También soporta el esquema `consumo[]` (`datosVelocidadNormal` + `datosVelocidadReducida`).
/// La vigencia es la fecha de vencimiento más lejana.
public enum BaitParser {
    static let mbPerGb = 1024

    public static func parse(_ data: Data, now: Date = Date(), zone: TimeZone = .current) throws -> UsageEntry {
        guard let root = JSON.object(data) else { throw CarrierError.carrier("Respuesta de Bait no es JSON válido") }
        guard root.bool("success") == true else {
            throw CarrierError.carrier(root.str("mensaje") ?? root.str("message") ?? "Respuesta de Mi Bait sin datos de consumo")
        }
        if let items = root.arr("data") {
            return try parseDataArray(items, now: now, zone: zone)
        }
        if let items = root.arr("consumo") {
            return try parseLegacyConsumo(root: root, items: items, now: now, zone: zone)
        }
        throw CarrierError.carrier(root.str("mensaje") ?? root.str("message") ?? "Respuesta de Mi Bait sin datos de consumo")
    }

    private static func parseDataArray(_ items: [Any], now: Date, zone: TimeZone) throws -> UsageEntry {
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

    private static func parseLegacyConsumo(root: [String: Any], items: [Any], now: Date, zone: TimeZone) throws -> UsageEntry {
        let today = DateUtil.startOfDay(now, zone)
        var buckets: [BucketUsage] = []
        for item in items.compactMap({ $0 as? [String: Any] }) {
            let name = item.str("nombre")
            guard name == "datosVelocidadNormal" || name == "datosVelocidadReducida" else { continue }
            let total = item.num("mb_totales") ?? 0
            let available = item.num("mb_disponibles") ?? 0
            let consumed = item.num("mb_usados") ?? max(0, total - available)
            if total > 0 || available > 0 {
                buckets.append(BucketUsage(
                    id: name!,
                    name: name == "datosVelocidadNormal" ? "Velocidad normal" : "Velocidad reducida",
                    consumedMB: consumed, totalMB: total, availableMB: available
                ))
            }
        }
        if buckets.isEmpty { throw CarrierError.carrier("Sin bolsas de datos activas en la línea Bait") }

        let expire = parseFlexibleDate(root.str("proxima_recarga"), zone)
        let unlimited = root.bool("esIlimitado") == true
        return UsageEntry(
            timestampMillis: DateUtil.millis(now),
            consumedMB: buckets.reduce(0) { $0 + $1.consumedMB },
            totalMB: buckets.reduce(0) { $0 + $1.totalMB },
            availableMB: buckets.reduce(0) { $0 + $1.availableMB },
            daysLeft: expire.map { max(0, DateUtil.daysBetween(today, $0, zone)) } ?? 0,
            cutoffDate: expire.map { DateUtil.longSpanish($0, zone) } ?? "",
            planName: unlimited ? "Bait Ilimitado" : "Mi Bait",
            buckets: buckets,
            updatedAt: DateUtil.time(now, zone),
            mbPerGb: mbPerGb
        )
    }

    private static func parseFlexibleDate(_ raw: String?, _ zone: TimeZone) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        if let iso = DateUtil.parseISODay(raw, zone) { return iso }
        // "dd/MM/yyyy"
        let parts = raw.prefix(10).split(separator: "/")
        if parts.count == 3, let d = Int(parts[0]), let m = Int(parts[1]), let y = Int(parts[2]) {
            return DateUtil.day(y, m, d, zone)
        }
        return nil
    }
}
