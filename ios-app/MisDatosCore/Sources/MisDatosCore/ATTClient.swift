import Foundation

/// Mi AT&T México (`miattweb.att.com.mx`). Nuevo: no existe en la app Android.
/// Flujo (docs/carriers-api.md §2): GET / (cookie crypto.sid + <meta __sk>) -> POST /api/auth/login
/// (cifrado CryptoJS.AES) -> POST /api/users/fetchUserBalances -> cerrar sesión (siempre).
/// El login estándar no tiene CAPTCHA, así que el refresco en segundo plano es viable.
public struct ATTClient: UsageProvider {
    /// Frase estática de `getPasswordKey()` del sitio (pública, en su JavaScript).
    static let passwordKey = "f758a9b0ea88f03fa3d4e2f0876b11d6"
    /// Respaldo documentado de `mixApiKey("334dcbed")` cuando el sitio no trae `__sk`.
    static let fallbackKF = "334dcbed"
    static let fallbackApiKey = "b5a0bab52d0227b35b1334dcbed7b1d"
    static let mobileUA = TelcelClient.mobileUA

    let baseURL: URL
    let makeHTTP: @Sendable () -> HTTPClient
    let clock: @Sendable () -> Date

    public init(baseURL: URL = URL(string: "https://miattweb.att.com.mx")!,
                makeHTTP: @escaping @Sendable () -> HTTPClient = { URLSessionHTTPClient() },
                clock: @escaping @Sendable () -> Date = { Date() }) {
        self.baseURL = baseURL
        self.makeHTTP = makeHTTP
        self.clock = clock
    }

    public func fetchUsage(phone rawPhone: String, password: String?) async throws -> UsageEntry {
        let phone = Phone.normalize(rawPhone)
        guard phone.count == 10, let password, !password.isEmpty else {
            throw CarrierError.carrier("Configura un número AT&T a 10 dígitos y tu contraseña")
        }
        // Un cliente por consulta: guarda la cookie crypto.sid solo en memoria.
        let http = makeHTTP()
        let session = try await bootstrap(http)
        let login = try await self.login(http, session, phone, password)

        let result: Result<UsageEntry, Error>
        do {
            result = .success(try await balances(http, session, login))
        } catch {
            result = .failure(error)
        }
        // Siempre cerrar la sesión, aunque algo falle. Sus errores se ignoran.
        _ = try? await post(http, session, "api/auth/logoutWithMigration", ["msisdn": phone], token: login.token)
        return try result.get()
    }

    struct Session {
        var key: String
        var subscriberId: String
    }

    struct Login {
        var token: String
        var subscriberType: String
    }

    /// Paso 1: GET / -> cookie (la guarda URLSession) + <meta name="__sk">.
    private func bootstrap(_ http: HTTPClient) async throws -> Session {
        var req = URLRequest(url: baseURL)
        req.setValue(Self.mobileUA, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html", forHTTPHeaderField: "Accept")
        let resp = try await http.send(req)
        guard resp.status == 200 else { throw CarrierError.carrier("AT&T respondió HTTP \(resp.status) al iniciar") }
        guard let key = Self.sessionKey(fromHTML: resp.text) else {
            throw CarrierError.carrier("AT&T cambió su sitio: no se encontró la llave de sesión")
        }
        return Session(key: key, subscriberId: Self.makeSubscriberId(now: clock()))
    }

    static func sessionKey(fromHTML html: String) -> String? {
        if let sk = html.firstMatch(#"<meta\s+name="__sk"\s+content="([^"]+)""#) { return sk }
        if html.firstMatch(#"<meta\s+name="__kf"\s+content="([^"]+)""#) == fallbackKF { return fallbackApiKey }
        return nil
    }

    /// `(Date.now().toString(36) + Math.random().toString(36).substring(4)).toUpperCase()`
    static func makeSubscriberId(now: Date) -> String {
        let ms = String(UInt64(now.timeIntervalSince1970 * 1000), radix: 36)
        let random = String(UInt64.random(in: 0...UInt64(1) << 52), radix: 36)
        return (ms + random.dropFirst(min(2, random.count))).uppercased()
    }

    /// Paso 2: login. Cualquier rechazo se trata como credenciales inválidas: NUNCA se reintenta.
    private func login(_ http: HTTPClient, _ s: Session, _ phone: String, _ password: String) async throws -> Login {
        let payload: [String: Any] = [
            "msisdn": phone,
            "encrypted_password": try CryptoJSAES.encrypt(password, passphrase: Self.passwordKey),
            "migrationAccepted": false,
        ]
        let (status, json) = try await post(http, s, "api/auth/login", payload, token: nil)
        if let token = json?.str("token"), !token.isEmpty {
            let type = json?.obj("userInfo")?.str("subscriber_type") ?? "postpaid"
            return Login(token: token, subscriberType: type)
        }
        let message = json?.str("statusMessage") ?? json?.str("message")
        if status >= 500 { throw CarrierError.loginBlocked("AT&T rechazó el inicio de sesión (HTTP \(status))") }
        throw CarrierError.invalidCredentials(message.map { "AT&T: \($0)" } ?? "Número o contraseña incorrectos")
    }

    /// Paso 3: saldos. Prepago (AT&T Go) usa balance_type 1 (datos); pospago/híbrido, null.
    private func balances(_ http: HTTPClient, _ s: Session, _ login: Login) async throws -> UsageEntry {
        let prepaid = login.subscriberType.lowercased().contains("prepaid")
        let body: [String: Any] = ["subscriber_type": login.subscriberType, "balance_type": prepaid ? 1 : NSNull()]
        let (status, json) = try await post(http, s, "api/users/fetchUserBalances", body, token: login.token)
        if status == 401 || status == 403 { throw CarrierError.sessionExpired("AT&T cerró la sesión") }

        var planName: String?
        if prepaid, let info = try? await post(http, s, "api/users/getPrepaidGeneralInfo", [:], token: login.token).1 {
            planName = info.obj("MTX_SS_GeneralInformationOutVO")?.obj("GeneralInformationVO")?.str("ProductOfferName")
        }
        if let json, let entry = try? ATTParser.parse(json, planName: planName, now: clock()) { return entry }

        // Líneas de la plataforma Fenix: mismo esquema de saldos en otro endpoint.
        if let fenix = try? await post(http, s, "api/att/users/fetchFenixBalances", [:], token: login.token).1 {
            return try ATTParser.parse(fenix, planName: planName, now: clock())
        }
        guard let json else { throw CarrierError.carrier("Respuesta de AT&T sin saldos (HTTP \(status))") }
        return try ATTParser.parse(json, planName: planName, now: clock())
    }

    /// POST con cuerpo `{ "encrypted_data": AES(JSON, __sk) }` y respuesta descifrada con la misma llave.
    private func post(_ http: HTTPClient, _ s: Session, _ path: String, _ body: [String: Any], token: String?) async throws -> (Int, [String: Any]?) {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("session", forHTTPHeaderField: "X-Crypto-Channel")
        req.setValue(s.subscriberId, forHTTPHeaderField: "subscriber_id")
        req.setValue(Self.mobileUA, forHTTPHeaderField: "User-Agent")
        req.setValue(baseURL.absoluteString, forHTTPHeaderField: "Origin")
        if let token {
            // El sitio NO manda el JWT tal cual: lo cifra como JSON.stringify(token) con __sk.
            req.setValue("Bearer \(try CryptoJSAES.encrypt(JSON.string(token), passphrase: s.key))", forHTTPHeaderField: "Authorization")
        }
        let encrypted = try CryptoJSAES.encrypt(JSON.string(body), passphrase: s.key)
        req.httpBody = JSON.data(["encrypted_data": encrypted])
        let resp = try await http.send(req)
        return (resp.status, Self.decodeResponse(resp.body, key: s.key))
    }

    /// Respuesta `{encrypted_data}` -> JSON descifrado; si viene en claro, se usa tal cual.
    static func decodeResponse(_ body: Data, key: String) -> [String: Any]? {
        guard let outer = JSON.object(body) else { return nil }
        guard let enc = outer.str("encrypted_data") else { return outer }
        guard let plain = try? CryptoJSAES.decrypt(enc, passphrase: key) else { return nil }
        return JSON.object(plain)
    }
}

/// Interpreta el JSON descifrado de fetchUserBalances (pospago `ServicePlan` o prepago `MTX_SS_GetBalanceOutVO`).
public enum ATTParser {
    static let mbPerGb = 1024

    public static func parse(_ json: [String: Any], planName: String? = nil, now: Date = Date(), zone: TimeZone = .current) throws -> UsageEntry {
        let root = (json["userBalances"] as Any?) ?? json
        var allowances: [[String: Any]] = []
        var servicePlan: [String: Any]?

        // A. Pospago / híbrido: userBalances[0].ServicePlan.allowances[]
        let containers: [[String: Any]] = (root as? [Any])?.compactMap { $0 as? [String: Any] } ?? [(root as? [String: Any]) ?? [:]]
        for c in containers {
            if let plan = c.obj("ServicePlan") {
                servicePlan = servicePlan ?? plan
                allowances += list(plan["allowances"])
            }
            // B. Prepago: MTX_SS_GetBalanceOutVO.BalanceVO.AllowanceVO[] (a veces un solo objeto).
            if let vo = c.obj("MTX_SS_GetBalanceOutVO")?.obj("BalanceVO") {
                allowances += list(vo["AllowanceVO"])
            }
        }
        if allowances.isEmpty && servicePlan == nil {
            throw CarrierError.carrier("Respuesta de AT&T sin bolsas de datos")
        }

        var buckets: [BucketUsage] = []
        var unlimited = false
        var latestEnd: Date?
        var baseEnd: Date?
        for (i, a) in allowances.enumerated() {
            let unit = (a.str("UnitType") ?? "").lowercased()
            guard let factor = unitToMB(unit) else { continue }
            let end = parseEndTime(a.str("EndTime"), zone)
            if let end, end <= now { continue } // ya venció
            let desc = [a.str("AllowanceDescription"), a.str("FriendlyName"), a.str("AllowanceName")]
                .compactMap { $0?.lowercased() }.joined(separator: " ")
            // Redes sociales y streaming no cuentan en la suma principal.
            if desc.contains("redes") || desc.contains("reaming") { continue }
            if (a.str("Unlimited") ?? "N").uppercased().hasPrefix("Y") { unlimited = true; continue }

            let total = ([String: Any].number(a["Quota"]) ?? 0) * factor
            let available = ([String: Any].number(a["RemainingQuota"]) ?? 0) * factor
            let used = [String: Any].number(a["UtilizedQuota"]).map { $0 * factor } ?? max(0, total - available)
            // tempdataInGB >= 99990 = "ilimitado" disfrazado.
            if total / Double(mbPerGb) >= 99990 { unlimited = true; continue }
            guard total > 0 || available > 0 else { continue }

            if let end, latestEnd.map({ end > $0 }) ?? true { latestEnd = end }
            let isBase = a.str("AllowanceID") != nil && a.str("AllowanceID") == servicePlan?.str("ProductRatePlanID")
                || (a.str("AllowanceOfferType") ?? "").lowercased() == "base"
            if isBase, let end { baseEnd = end }
            buckets.append(BucketUsage(
                id: a.str("AllowanceID") ?? "att-\(i)",
                name: a.str("FriendlyName") ?? a.str("AllowanceName") ?? "Datos",
                consumedMB: used, totalMB: total, availableMB: available
            ))
        }
        if buckets.isEmpty && !unlimited { throw CarrierError.carrier("Sin bolsas de datos activas en la línea AT&T") }

        let cutoff = baseEnd ?? latestEnd
        let today = DateUtil.startOfDay(now, zone)
        let daysLeft = servicePlan?.num("remainCutOffDays").map { Int($0) }
            ?? cutoff.map { max(0, DateUtil.daysBetween(today, $0, zone)) } ?? 0
        return UsageEntry(
            timestampMillis: DateUtil.millis(now),
            consumedMB: buckets.reduce(0) { $0 + $1.consumedMB },
            totalMB: buckets.reduce(0) { $0 + $1.totalMB },
            availableMB: buckets.reduce(0) { $0 + $1.availableMB },
            daysLeft: daysLeft,
            cutoffDate: cutoff.map { DateUtil.longSpanish($0, zone) } ?? "",
            planName: servicePlan?.str("ProductRatePlanName") ?? planName ?? "Mi AT&T",
            buckets: buckets,
            updatedAt: DateUtil.time(now, zone),
            mbPerGb: mbPerGb,
            unlimited: unlimited && buckets.isEmpty
        )
    }

    private static func list(_ any: Any?) -> [[String: Any]] {
        if let arr = any as? [Any] { return arr.compactMap { $0 as? [String: Any] } }
        if let one = any as? [String: Any] { return [one] }
        return []
    }

    /// KBytes / 1024 = MB; MBytes = MB; GBytes * 1024. Otras unidades (minutos, SMS, pesos) se ignoran.
    static func unitToMB(_ unit: String) -> Double? {
        switch unit {
        case "kbytes", "kb": 1.0 / 1024
        case "mbytes", "mb": 1
        case "gbytes", "gb": 1024
        default: nil
        }
    }

    /// "2026-10-28T23:59:59" (hora local) -> Date.
    static func parseEndTime(_ s: String?, _ zone: TimeZone) -> Date? {
        guard let s, s.count >= 10 else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        for pattern in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss"] {
            f.dateFormat = pattern
            if let d = f.date(from: String(s.prefix(19))) { return d }
        }
        return DateUtil.parseISODay(s, zone).flatMap { DateUtil.calendar(zone).date(byAdding: .second, value: 86399, to: $0) }
    }
}
