import Foundation

/// Mi AT&T México (`miattweb.att.com.mx`).
/// - `POST /api/auth/login` está protegido por F5 Bot Protection (`volt-adc`), por lo que el usuario inicia sesión
///   una vez en el portal real dentro de la app (`ATTLoginView`) y se guarda el JWT de sesión en el Keychain.
/// - Las consultas de saldo (`GET /` + `POST /api/users/fetchUserBalances` / `get-share` / `fetchFenixBalances`) NO están
///   bloqueadas por el antibots y funcionan en segundo plano desde el widget cifrando con `__sk` (`CryptoJS.AES`).
public struct ATTClient: UsageProvider {
    /// Frase estática de `getPasswordKey()` del sitio (pública, en su JavaScript).
    static let passwordKey = "f758a9b0ea88f03fa3d4e2f0876b11d6"
    /// Respaldo documentado de `mixApiKey("334dcbed")` cuando el sitio no trae `__sk`.
    public static let fallbackKF = "334dcbed"
    public static let fallbackApiKey = "b5a0bab52d0227b35b1334dcbed7b1d"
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
        guard phone.count == 10 else {
            throw CarrierError.carrier("Configura un número AT&T a 10 dígitos")
        }
        guard let secret = password?.trimmingCharacters(in: .whitespacesAndNewlines), !secret.isEmpty else {
            throw CarrierError.sessionExpired("Edita la línea y toca «Iniciar sesión en AT&T»")
        }

        // Un cliente por consulta: guarda la cookie crypto.sid solo en memoria.
        let http = makeHTTP()
        let session = try await bootstrap(http)

        // Modo 1 (producción): secreto de sesión capturado al iniciar sesión en ATTLoginView.
        if let webLogin = Self.parseStoredSession(secret) {
            return try await balances(http, session, webLogin)
        }

        // Modo 2 (respaldo / pruebas unitarias con contraseña directa).
        let login = try await self.login(http, session, phone, secret)
        let result: Result<UsageEntry, Error>
        do {
            result = .success(try await balances(http, session, login))
        } catch {
            result = .failure(error)
        }
        _ = try? await post(http, session, "api/auth/logoutWithMigration", ["msisdn": phone], token: login.token)
        return try result.get()
    }

    struct Session {
        var key: String
        var subscriberId: String
    }

    struct Login: Equatable {
        var token: String
        var subscriberType: String
        var isAmdocsPrepaid: Bool = false
    }

    // MARK: - Sesión web capturada desde WKWebView

    /// Convierte los datos capturados en el portal Mi AT&T (`AUTH_TOKEN` de localStorage o respuesta cifrada de login)
    /// en una cadena JSON lista para guardarse en el Keychain.
    public static func encodeWebSession(authTokenEncrypted: String? = nil,
                                        loginResponseBody: Data? = nil,
                                        sessionKey: String?,
                                        userInfoJSON: String? = nil) -> String? {
        let key = (sessionKey?.isEmpty == false) ? sessionKey! : fallbackApiKey
        var rawToken: String?
        var rawType: Any?

        if let body = loginResponseBody, let decoded = decodeResponse(body, key: key) {
            if let tok = decoded.str("token"), !tok.isEmpty {
                rawToken = tok
            }
            rawType = decoded.obj("userInfo")?["subscriber_type"]
        }

        if rawToken == nil, let encTok = authTokenEncrypted, !encTok.isEmpty {
            if let decrypted = try? CryptoJSAES.decrypt(encTok, passphrase: key) {
                if let parsed = (try? JSONSerialization.jsonObject(with: Data(decrypted.utf8), options: [.fragmentsAllowed])) as? String,
                   !parsed.isEmpty {
                    rawToken = parsed
                } else {
                    let trimmed = decrypted.trimmingCharacters(in: CharacterSet(charactersIn: "\" \n\r\t"))
                    if !trimmed.isEmpty { rawToken = trimmed }
                }
            }
        }

        if rawType == nil, let infoText = userInfoJSON, !infoText.isEmpty,
           let infoObj = unwrapJSONObject(Data(infoText.utf8)) {
            rawType = infoObj["subscriber_type"]
        }

        guard let token = rawToken, !token.isEmpty else { return nil }
        let norm = normalizeSubscriberType(rawType)
        let stored: [String: Any] = [
            "att_session": true,
            "token": token,
            "subscriber_type": norm.type,
            "amdocs": norm.amdocs,
        ]
        return JSON.string(stored)
    }

    public static func hasValidStoredSession(_ secret: String?) -> Bool {
        guard let secret else { return false }
        return parseStoredSession(secret) != nil
    }

    static func parseStoredSession(_ secret: String) -> Login? {
        guard secret.hasPrefix("{"),
              let obj = JSON.object(secret),
              obj.bool("att_session") == true,
              let token = obj.str("token"), !token.isEmpty else { return nil }
        let norm = normalizeSubscriberType(obj["subscriber_type"])
        let amdocs = obj.bool("amdocs") ?? norm.amdocs
        return Login(token: token, subscriberType: norm.type, isAmdocsPrepaid: amdocs)
    }

    /// Replica `setSubscriberInfo()` de `miattweb.att.com.mx`:
    /// 1/"prepaid" -> prepaid; 2/"postpaid" -> postpaid; 3/"hybrid" -> hybrid; 4/"fenix" -> fenix; 99/"amdocs" -> prepaid Amdocs.
    static func normalizeSubscriberType(_ raw: Any?) -> (type: String, amdocs: Bool) {
        if let n = [String: Any].number(raw).map({ Int($0) }) {
            switch n {
            case 1: return ("prepaid", false)
            case 2: return ("postpaid", false)
            case 3: return ("hybrid", false)
            case 4: return ("fenix", false)
            case 99: return ("prepaid", true)
            default: break
            }
        }
        if let s = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !s.isEmpty {
            switch s {
            case "1", "prepaid": return ("prepaid", false)
            case "2", "postpaid": return ("postpaid", false)
            case "3", "hybrid": return ("hybrid", false)
            case "4", "fenix": return ("fenix", false)
            case "99", "amdocs": return ("prepaid", true)
            default: return (s, false)
            }
        }
        return ("postpaid", false)
    }

    // MARK: - Red y Cifrado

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

    public static func sessionKey(fromHTML html: String) -> String? {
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

    /// Paso 2 (solo modo contraseña directa).
    private func login(_ http: HTTPClient, _ s: Session, _ phone: String, _ password: String) async throws -> Login {
        let payload: [String: Any] = [
            "msisdn": phone,
            "encrypted_password": try CryptoJSAES.encrypt(password, passphrase: Self.passwordKey),
            "migrationAccepted": false,
        ]
        let (status, json, rawText) = try await postRaw(http, s, "api/auth/login", payload, token: nil)
        if let token = json?.str("token"), !token.isEmpty {
            let norm = Self.normalizeSubscriberType(json?.obj("userInfo")?["subscriber_type"])
            return Login(token: token, subscriberType: norm.type, isAmdocsPrepaid: norm.amdocs)
        }
        if status == 403 && (json == nil || rawText.localizedCaseInsensitiveContains("Bot Protection")) {
            throw CarrierError.sessionExpired("Edita la línea y toca «Iniciar sesión en AT&T»")
        }
        let message = json?.str("statusMessage") ?? json?.str("message")
        if status >= 500 { throw CarrierError.loginBlocked("AT&T rechazó el inicio de sesión (HTTP \(status))") }
        throw CarrierError.invalidCredentials(message.map { "AT&T: \($0)" } ?? "Número o contraseña incorrectos")
    }

    /// Paso 3: saldos. Soporta pospago, AT&T Compártelo (`get-share`), híbrido, prepago Amdocs, prepago legado y Fenix.
    private func balances(_ http: HTTPClient, _ s: Session, _ login: Login) async throws -> UsageEntry {
        let now = clock()

        // 1. Líneas Fenix consultan primero su propio endpoint.
        if login.subscriberType == "fenix" {
            let (fStatus, fenix) = try await post(http, s, "api/att/users/fetchFenixBalances", [:], token: login.token)
            if fStatus == 401 || fStatus == 403 {
                throw CarrierError.sessionExpired("La sesión de AT&T expiró; vuelve a iniciar sesión en la app")
            }
            if let fenix, let entry = try? ATTParser.parse(fenix, now: now) { return entry }
        }

        // 2. Consulta principal en `fetchUserBalances`.
        let isLegacyPrepaid = login.subscriberType == "prepaid" && !login.isAmdocsPrepaid
        let apiSubscriberType = login.isAmdocsPrepaid ? "postpaid" : login.subscriberType
        let body: [String: Any] = ["subscriber_type": apiSubscriberType, "balance_type": isLegacyPrepaid ? 1 : NSNull()]
        let (status, json) = try await post(http, s, "api/users/fetchUserBalances", body, token: login.token)
        if status == 401 || status == 403 {
            throw CarrierError.sessionExpired("La sesión de AT&T expiró; vuelve a iniciar sesión en la app")
        }

        var planName: String?
        if isLegacyPrepaid, let info = try? await post(http, s, "api/users/getPrepaidGeneralInfo", [:], token: login.token).1 {
            planName = info.obj("MTX_SS_GeneralInformationOutVO")?.obj("GeneralInformationVO")?.str("ProductOfferName")
        }

        // Si el plan es AT&T Compártelo, obtener también la bolsa compartida de `/api/att/smart-limit/get-share`.
        let detectedPlanName = ATTParser.extractServicePlan(from: json)?.str("ProductRatePlanName") ?? planName ?? ""
        let isCompartelo = detectedPlanName.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .contains("compartelo")
        var shareBucket: BucketUsage?
        if isCompartelo, let shareJson = try? await post(http, s, "api/att/smart-limit/get-share", [:], token: login.token).1 {
            shareBucket = ATTParser.parseShareBucket(shareJson)
        }

        if let json, let entry = try? ATTParser.parse(json, planName: planName, sharedBucket: shareBucket, now: now) {
            return entry
        }

        // 3. Respaldo AT&T Compártelo: si `ServicePlan` vino sin bolsas individuales aunque el nombre no dijera Compártelo.
        if !isCompartelo,
           let shareJson = try? await post(http, s, "api/att/smart-limit/get-share", [:], token: login.token).1,
           let extraShare = ATTParser.parseShareBucket(shareJson) {
            if let json, let entry = try? ATTParser.parse(json, planName: planName, sharedBucket: extraShare, now: now) {
                return entry
            }
            return ATTParser.entryFromShareOnly(extraShare, planName: detectedPlanName.isEmpty ? nil : detectedPlanName, now: now)
        }

        // 4. Respaldo cruzado prepago <-> pospago/Amdocs.
        let altBody: [String: Any] = isLegacyPrepaid
            ? ["subscriber_type": "postpaid", "balance_type": NSNull()]
            : ["subscriber_type": "prepaid", "balance_type": 1]
        if let altJson = try? await post(http, s, "api/users/fetchUserBalances", altBody, token: login.token).1 {
            if !isLegacyPrepaid, planName == nil,
               let info = try? await post(http, s, "api/users/getPrepaidGeneralInfo", [:], token: login.token).1 {
                planName = info.obj("MTX_SS_GeneralInformationOutVO")?.obj("GeneralInformationVO")?.str("ProductOfferName")
            }
            if let entry = try? ATTParser.parse(altJson, planName: planName, now: now) {
                return entry
            }
        }

        // 5. Respaldo Fenix (`fenixBalances.responseSubscriber.freeUnits`).
        if login.subscriberType != "fenix",
           let fenix = try? await post(http, s, "api/att/users/fetchFenixBalances", [:], token: login.token).1,
           let entry = try? ATTParser.parse(fenix, planName: planName, now: now) {
            return entry
        }

        guard let json else { throw CarrierError.carrier("Respuesta de AT&T sin saldos (HTTP \(status))") }
        return try ATTParser.parse(json, planName: planName, sharedBucket: shareBucket, now: now)
    }

    private func post(_ http: HTTPClient, _ s: Session, _ path: String, _ body: [String: Any], token: String?) async throws -> (Int, [String: Any]?) {
        let (status, json, _) = try await postRaw(http, s, path, body, token: token)
        return (status, json)
    }

    /// POST con cuerpo `{ "encrypted_data": AES(JSON, __sk) }` y respuesta descifrada con la misma llave.
    private func postRaw(_ http: HTTPClient, _ s: Session, _ path: String, _ body: [String: Any], token: String?) async throws -> (Int, [String: Any]?, String) {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("session", forHTTPHeaderField: "X-Crypto-Channel")
        req.setValue(s.subscriberId, forHTTPHeaderField: "subscriber_id")
        req.setValue(Self.mobileUA, forHTTPHeaderField: "User-Agent")
        req.setValue(baseURL.absoluteString, forHTTPHeaderField: "Origin")
        req.setValue(baseURL.absoluteString + "/", forHTTPHeaderField: "Referer")
        if let token {
            // El sitio NO manda el JWT tal cual: lo cifra como JSON.stringify(token) con __sk.
            req.setValue("Bearer \(try CryptoJSAES.encrypt(JSON.string(token), passphrase: s.key))", forHTTPHeaderField: "Authorization")
        }
        let encrypted = try CryptoJSAES.encrypt(JSON.string(body), passphrase: s.key)
        req.httpBody = JSON.data(["encrypted_data": encrypted])
        let resp = try await http.send(req)
        return (resp.status, Self.decodeResponse(resp.body, key: s.key), resp.text)
    }

    /// Respuesta `{encrypted_data}` -> JSON descifrado (soporta serialización simple o doble del BFF de AT&T).
    public static func decodeResponse(_ body: Data, key: String) -> [String: Any]? {
        guard let outer = unwrapJSONObject(body) else { return nil }
        guard let enc = outer.str("encrypted_data") else { return outer }
        guard let plain = try? CryptoJSAES.decrypt(enc, passphrase: key) else { return nil }
        return unwrapJSONObject(Data(plain.utf8))
    }

    /// Desenvuelve un objeto JSON aunque venga doblemente serializado como String JSON (`"\"{\\\"a\\\":1}\""`).
    static func unwrapJSONObject(_ data: Data) -> [String: Any]? {
        var current: Any? = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        for _ in 0..<2 {
            if let dict = current as? [String: Any] { return dict }
            if let str = current as? String {
                current = try? JSONSerialization.jsonObject(with: Data(str.utf8), options: [.fragmentsAllowed])
            } else {
                break
            }
        }
        return current as? [String: Any]
    }
}

/// Interpreta el JSON descifrado de `fetchUserBalances` (pospago/Amdocs `ServicePlan`, prepago `MTX_SS_GetBalanceOutVO`,
/// AT&T Compártelo `get-share` o Fenix `fenixBalances.responseSubscriber.freeUnits`).
public enum ATTParser {
    static let mbPerGb = 1024

    public static func parse(_ json: [String: Any],
                             planName: String? = nil,
                             sharedBucket: BucketUsage? = nil,
                             now: Date = Date(),
                             zone: TimeZone = .current) throws -> UsageEntry {
        // C. Plataforma Fenix: `fenixBalances.responseSubscriber.freeUnits[]` (valores en MB).
        if let freeUnits = json.obj("fenixBalances")?.obj("responseSubscriber")?.arr("freeUnits") {
            return try parseFenix(freeUnits, planName: planName, now: now, zone: zone)
        }

        let root = (json["userBalances"] as Any?) ?? json
        var allowances: [[String: Any]] = []
        var servicePlan: [String: Any]?

        // A. Pospago / híbrido / prepago Amdocs: userBalances[0].ServicePlan.allowances[]
        let containers: [[String: Any]] = (root as? [Any])?.compactMap { $0 as? [String: Any] } ?? [(root as? [String: Any]) ?? [:]]
        for c in containers {
            if let plan = c.obj("ServicePlan") {
                servicePlan = servicePlan ?? plan
                allowances += list(plan["allowances"])
            }
            // B. Prepago legado: MTX_SS_GetBalanceOutVO.BalanceVO.AllowanceVO[] (a veces un solo objeto).
            if let vo = c.obj("MTX_SS_GetBalanceOutVO")?.obj("BalanceVO") {
                allowances += list(vo["AllowanceVO"])
            }
        }
        if allowances.isEmpty && servicePlan == nil && sharedBucket == nil {
            throw CarrierError.carrier("Respuesta de AT&T sin bolsas de datos")
        }

        let resolvedPlanName = servicePlan?.str("ProductRatePlanName") ?? servicePlan?.str("ProductOfferName") ?? planName ?? "Mi AT&T"
        let isArmalo = resolvedPlanName.localizedCaseInsensitiveContains("rmalo")
            || servicePlan?.str("ProductOfferID") == "283945505"

        var buckets: [BucketUsage] = []
        if let sharedBucket { buckets.append(sharedBucket) }
        var unlimited = false
        var latestEnd: Date?
        var baseEnd: Date?
        var amdocsPlanEnd: Date?

        for (i, a) in allowances.enumerated() {
            let unit = (a.str("UnitType") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let friendly = a.str("FriendlyName") ?? ""
            let isPlanRateMatch = a.str("AllowanceID") != nil && a.str("AllowanceID") == servicePlan?.str("ProductRatePlanID")

            // Vigencia del plan en registros de control ("ocurrencia", "sms", "minutos") igual que `att_main.js`.
            if ["ocurrencia", "sms", "minutos", "minutes", "m"].contains(unit) {
                if isPlanRateMatch, let end = parseEndTime(a.str("EndTime"), zone), end > now {
                    baseEnd = baseEnd ?? end
                }
                if unit == "ocurrencia", ["AT&T Más", "AT&T Prepago", "ATT Prepago"].contains(friendly),
                   let end = parseEndTime(a.str("EndTime"), zone), end > now {
                    amdocsPlanEnd = end
                }
            }

            guard let factor = unitToMB(unit) else { continue }
            let end = parseEndTime(a.str("EndTime"), zone)
            if let end, end <= now { continue } // ya venció

            if friendly.lowercased().contains("cobex") { continue }

            let rawQuota = ([String: Any].number(a["Quota"]) ?? 0) * factor
            let available = ([String: Any].number(a["RemainingQuota"]) ?? 0) * factor
            let rawUsed = [String: Any].number(a["UtilizedQuota"]).map { $0 * factor }
            // En paquetes adicionales (`processAddOnBundle`), `Quota` puede venir vacío o en 0.
            let total = rawQuota > 0 ? rawQuota : (available + (rawUsed ?? 0))
            let used = rawUsed ?? max(0, total - available)
            let isUnlim = isUnlimitedFlag(a["Unlimited"]) || (total / Double(mbPerGb) >= 99990)

            // Clasificación de redes sociales / streaming fiel a `att_main.js`:
            // revisa `AllowanceName` (en Ármalo) o `AllowanceDescription` (o `FriendlyName` si no hay descripción),
            // sin descartar paquetes generales cuyo nombre comercial mencione redes.
            let rawDesc = isArmalo
                ? (a.str("AllowanceName") ?? a.str("AllowanceDescription") ?? friendly)
                : (a.str("AllowanceDescription") ?? friendly)
            let desc = rawDesc.lowercased()
            let mentionsGeneralData = desc.contains("datos") || desc.contains("internet") || desc.contains("navegac")
            let isSocial = (desc.contains("redes") || desc.contains("rrss") || desc.contains("whatsapp ilimitado"))
                && !desc.contains("promocion") && !mentionsGeneralData
            let isStreaming = desc.contains("reaming") && !mentionsGeneralData
            if isSocial || isStreaming { continue }

            if isUnlim { unlimited = true; continue }
            guard total > 0 || available > 0 else { continue }

            if let end, latestEnd.map({ end > $0 }) ?? true { latestEnd = end }
            let isBase = isPlanRateMatch || (a.str("AllowanceOfferType") ?? "").lowercased() == "base"
            if isBase, let end { baseEnd = end }
            buckets.append(BucketUsage(
                id: a.str("AllowanceID") ?? "att-\(i)",
                name: a.str("FriendlyName") ?? a.str("AllowanceName") ?? a.str("AllowanceDescription") ?? "Datos",
                consumedMB: used, totalMB: total, availableMB: available
            ))
        }

        if buckets.isEmpty && !unlimited {
            let units = Array(Set(allowances.compactMap { $0.str("UnitType") })).sorted().joined(separator: ", ")
            let detail = units.isEmpty ? "" : " (unidades: \(units))"
            throw CarrierError.carrier("Sin bolsas de datos activas en la línea AT&T\(detail)")
        }

        let servicePlanExpire = parseEndTime(
            servicePlan?.str("ExpirationDate") ?? servicePlan?.str("prepaidEndDate") ?? servicePlan?.str("paymentDueDate"),
            zone
        )
        let cutoff = baseEnd ?? amdocsPlanEnd ?? latestEnd ?? servicePlanExpire
        let today = DateUtil.startOfDay(now, zone)
        let daysLeft = servicePlan?.num("remainCutOffDays").flatMap { $0 > 0 ? Int($0) : nil }
            ?? cutoff.map { max(0, DateUtil.daysBetween(today, $0, zone)) }
            ?? servicePlan?.num("remainCutOffDays").map { Int($0) }
            ?? 0
        return UsageEntry(
            timestampMillis: DateUtil.millis(now),
            consumedMB: buckets.reduce(0) { $0 + $1.consumedMB },
            totalMB: buckets.reduce(0) { $0 + $1.totalMB },
            availableMB: buckets.reduce(0) { $0 + $1.availableMB },
            daysLeft: daysLeft,
            cutoffDate: cutoff.map { DateUtil.longSpanish($0, zone) } ?? "",
            planName: resolvedPlanName,
            buckets: buckets,
            updatedAt: DateUtil.time(now, zone),
            mbPerGb: mbPerGb,
            unlimited: unlimited && buckets.isEmpty
        )
    }

    static func extractServicePlan(from json: [String: Any]?) -> [String: Any]? {
        guard let json else { return nil }
        let root = (json["userBalances"] as Any?) ?? json
        let containers: [[String: Any]] = (root as? [Any])?.compactMap { $0 as? [String: Any] } ?? [(root as? [String: Any]) ?? [:]]
        return containers.lazy.compactMap { $0.obj("ServicePlan") }.first
    }

    /// Extrae la bolsa "Internet" de `/api/att/smart-limit/get-share` (`inclMgBucket` y `disMgBucket` vienen en GB).
    public static func parseShareBucket(_ json: [String: Any]) -> BucketUsage? {
        guard let dataArr = json.arr("data")?.compactMap({ $0 as? [String: Any] }),
              let containers = dataArr.first?.arr("Container")?.compactMap({ $0 as? [String: Any] }),
              let internet = containers.first(where: { ($0.str("name") ?? "").caseInsensitiveCompare("Internet") == .orderedSame }) else {
            return nil
        }
        let totalGB = internet.num("inclMgBucket") ?? 0
        let availGB = internet.num("disMgBucket") ?? 0
        guard totalGB > 0 || availGB > 0 else { return nil }
        let totalMB = totalGB * Double(mbPerGb)
        let availMB = availGB * Double(mbPerGb)
        return BucketUsage(
            id: "att-share",
            name: "Internet compartido",
            consumedMB: max(0, totalMB - availMB),
            totalMB: totalMB,
            availableMB: availMB
        )
    }

    static func entryFromShareOnly(_ share: BucketUsage, planName: String?, now: Date, zone: TimeZone = .current) -> UsageEntry {
        UsageEntry(
            timestampMillis: DateUtil.millis(now),
            consumedMB: share.consumedMB,
            totalMB: share.totalMB,
            availableMB: share.availableMB,
            daysLeft: 0,
            cutoffDate: "",
            planName: planName ?? "AT&T Compártelo",
            buckets: [share],
            updatedAt: DateUtil.time(now, zone),
            mbPerGb: mbPerGb
        )
    }

    private static func parseFenix(_ freeUnits: [Any], planName: String?, now: Date, zone: TimeZone) throws -> UsageEntry {
        var buckets: [BucketUsage] = []
        for (i, item) in freeUnits.compactMap({ $0 as? [String: Any] }).enumerated() {
            let name = item.str("name") ?? ""
            guard name == "Free Units" || name == "Free Units 2" else { continue }
            guard let fu = item.obj("freeUnit") else { continue }
            let total = fu.num("totalAmt") ?? 0
            let available = fu.num("unusedAmt") ?? 0
            let used = max(0, total - available)
            guard total > 0 || available > 0 else { continue }
            buckets.append(BucketUsage(
                id: "fenix-\(i)",
                name: name == "Free Units" ? "Datos Incluidos" : "Datos",
                consumedMB: used, totalMB: total, availableMB: available
            ))
        }
        if buckets.isEmpty { throw CarrierError.carrier("Sin bolsas de datos activas en la línea AT&T") }
        return UsageEntry(
            timestampMillis: DateUtil.millis(now),
            consumedMB: buckets.reduce(0) { $0 + $1.consumedMB },
            totalMB: buckets.reduce(0) { $0 + $1.totalMB },
            availableMB: buckets.reduce(0) { $0 + $1.availableMB },
            daysLeft: 0,
            cutoffDate: "",
            planName: planName ?? "Mi AT&T",
            buckets: buckets,
            updatedAt: DateUtil.time(now, zone),
            mbPerGb: mbPerGb
        )
    }

    private static func isUnlimitedFlag(_ raw: Any?) -> Bool {
        if let n = raw as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
            return n.intValue == 1
        }
        if let s = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
            return s == "Y" || s == "YES" || s == "TRUE" || s == "1"
        }
        return false
    }

    private static func list(_ any: Any?) -> [[String: Any]] {
        if let arr = any as? [Any] { return arr.compactMap { $0 as? [String: Any] } }
        if let one = any as? [String: Any] { return [one] }
        return []
    }

    /// Replica `dataToGB` / `dataconversion` de `att_main.js`:
    /// soporta `"bytes"`, `"kilobytes"`/`"kbytes"`/`"kb"`, `"megabytes"`/`"mbytes"`/`"mb"`, `"gigabytes"`/`"gbytes"`/`"gb"`.
    static func unitToMB(_ unit: String) -> Double? {
        switch unit {
        case "bytes", "byte", "b": 1.0 / (1024.0 * 1024.0)
        case "kilobytes", "kilobyte", "kbytes", "kbyte", "kb": 1.0 / 1024.0
        case "megabytes", "megabyte", "mbytes", "mbyte", "mb": 1.0
        case "gigabytes", "gigabyte", "gbytes", "gbyte", "gb": 1024.0
        case "terabytes", "terabyte", "tbytes", "tbyte", "tb": 1024.0 * 1024.0
        default: nil
        }
    }

    /// "2026-10-28T23:59:59" o "2026-10-28 00:00:00" (hora local) -> Date.
    /// Si la hora viene en `00:00:00`, se interpreta como fin de ese día (`23:59:59`).
    static func parseEndTime(_ s: String?, _ zone: TimeZone) -> Date? {
        guard let s, s.count >= 10 else { return nil }
        let prefix19 = String(s.prefix(19))
        if prefix19.hasSuffix("00:00:00"),
           let dayStart = DateUtil.parseISODay(s, zone) {
            return DateUtil.calendar(zone).date(byAdding: .second, value: 86399, to: dayStart)
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        for pattern in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss"] {
            f.dateFormat = pattern
            if let d = f.date(from: prefix19) { return d }
        }
        return DateUtil.parseISODay(s, zone).flatMap { DateUtil.calendar(zone).date(byAdding: .second, value: 86399, to: $0) }
    }
}
