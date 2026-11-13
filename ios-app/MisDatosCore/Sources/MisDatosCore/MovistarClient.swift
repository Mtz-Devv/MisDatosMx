import CryptoKit
import Foundation

/// Mi Movistar. El login tiene reCAPTCHA v3: el usuario inicia sesión en la app (WKWebView) y se
/// guarda su token `p_id` en el Keychain. Con ese token se consulta el consumo y se descifra.
/// Ver docs/carriers-api.md §3.
public struct MovistarClient: UsageProvider {
    public static let guardKeyName = "movistar_guard_key"
    /// Llave pública del sitio (viene en su HTML como Base64); respaldo si no se puede leer.
    public static let fallbackGuardKey = "03818954072261267933921453028068"

    let baseURL: URL
    let http: HTTPClient
    let keys: KeyCache

    public init(baseURL: URL = URL(string: "https://mi.movistar.com.mx")!, http: HTTPClient = URLSessionHTTPClient(),
                keys: KeyCache = InMemoryKeyCache()) {
        self.baseURL = baseURL
        self.http = http
        self.keys = keys
    }

    /// - Parameter password: el token de sesión `p_id` capturado al iniciar sesión.
    public func fetchUsage(phone: String, password: String?) async throws -> UsageEntry {
        let token = password?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !token.isEmpty else { throw CarrierError.sessionExpired("Inicia sesión en Movistar desde la app") }
        let content = try await fetchContent(token)
        return try MovistarParser.parse(Data(try await decrypt(content).utf8))
    }

    private func fetchContent(_ token: String) async throws -> String {
        var req = URLRequest(url: baseURL.appendingPathComponent("consumptions-controller/datos-iniciales"))
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(token, forHTTPHeaderField: "Authorization") // el p_id va tal cual, sin "Bearer"
        let resp = try await http.send(req)
        // Sin "content" válido = el token ya no sirve. Reintentar no ayuda.
        guard let content = JSON.object(resp.body)?.str("content"), content.contains(":") else {
            throw CarrierError.sessionExpired("Tu sesión de Movistar expiró: abre la app e inicia sesión de nuevo")
        }
        return content
    }

    /// "<cifrado>:<iv>". Si la llave guardada ya no descifra, se lee la actual de la página y se reintenta una vez.
    private func decrypt(_ content: String) async throws -> String {
        let parts = content.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }) else {
            throw CarrierError.carrier("Respuesta cifrada de Movistar inválida")
        }
        let cached = keys.get(Self.guardKeyName)
        let key: String
        if let cached { key = cached } else { key = await currentGuardKey() }
        if let plain = try? MovistarCrypto.decrypt(parts[0], iv: parts[1], guardKey: key) { return plain }
        let fresh = await currentGuardKey()
        guard fresh != key, let plain = try? MovistarCrypto.decrypt(parts[0], iv: parts[1], guardKey: fresh) else {
            throw CarrierError.carrier("No se pudo descifrar la respuesta de Movistar")
        }
        return plain
    }

    /// Llave vigente según la página de login; si no se puede leer, la conocida.
    private func currentGuardKey() async -> String {
        let html = try? await http.send(URLRequest(url: baseURL.appendingPathComponent("login"))).text
        let key = html.flatMap(Self.extractGuardKey) ?? Self.fallbackGuardKey
        keys.put(Self.guardKeyName, key)
        return key
    }

    /// Busca `guardString = "<base64>"` en el HTML.
    public static func extractGuardKey(_ html: String) -> String? {
        html.firstMatch(#"guardString\s*=\s*["']([^"']+)["']"#).flatMap(decodeGuardString)
    }

    /// El guardString es Base64 de una llave de 32 caracteres (AES-256).
    public static func decodeGuardString(_ base64: String) -> String? {
        guard let data = Data(base64Encoded: base64.trimmingCharacters(in: .whitespaces)),
              let s = String(data: data, encoding: .utf8), s.count == 32 else { return nil }
        return s
    }
}

/// AES-256-GCM como lo usa el sitio de Movistar (WebCrypto): la etiqueta de 128 bits va al final.
public enum MovistarCrypto {
    public static func decrypt(_ cipherB64Url: String, iv ivB64Url: String, guardKey: String) throws -> String {
        guard let combined = base64Url(cipherB64Url), let iv = base64Url(ivB64Url), combined.count > 16,
              let keyBytes = guardKey.data(using: .isoLatin1), keyBytes.count == 32 else {
            throw CarrierError.carrier("Cifrado de Movistar inválido")
        }
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv),
                                        ciphertext: combined.dropLast(16), tag: combined.suffix(16))
        let plain = try AES.GCM.open(box, using: SymmetricKey(data: keyBytes))
        return String(decoding: plain, as: UTF8.self)
    }

    /// `cxyz()` del sitio: "<base64url(cifrado+tag)>:<base64url(iv)>". Útil para pruebas.
    public static func encrypt(_ plaintext: String, guardKey: String, iv: Data? = nil) throws -> String {
        let key = SymmetricKey(data: guardKey.data(using: .isoLatin1)!)
        let nonce = try iv.map { try AES.GCM.Nonce(data: $0) } ?? AES.GCM.Nonce()
        let box = try AES.GCM.seal(Data(plaintext.utf8), using: key, nonce: nonce)
        return "\(toBase64Url(box.ciphertext + box.tag)):\(toBase64Url(Data(nonce)))"
    }

    /// Acepta Base64 normal o URL-safe, con o sin "=".
    static func base64Url(_ value: String) -> Data? {
        var s = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "="))
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }

    static func toBase64Url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }
}

/// Interpreta el JSON descifrado de /consumptions-controller/datos-iniciales.
/// Suma las bolsas de navegación de `bolton[]` e ignora Redes Sociales, Minutos y SMS.
public enum MovistarParser {
    static let mbPerGb = 1024

    public static func parse(_ data: Data, now: Date = Date(), zone: TimeZone = .current) throws -> UsageEntry {
        guard let root = JSON.object(data) else { throw CarrierError.carrier("Respuesta de Movistar no es JSON válido") }
        let boltons = (root.arr("bolton") ?? []).compactMap { $0 as? [String: Any] }
        if boltons.isEmpty { throw CarrierError.carrier("Sin bolsas de datos activas en la línea Movistar") }

        var buckets: [BucketUsage] = []
        var latest: Date?
        var unlimited = false
        func track(_ d: Date?) { if let d, latest.map({ d > $0 }) ?? true { latest = d } }

        for item in boltons {
            let name = (item.str("name") ?? "").trimmingCharacters(in: .whitespaces)
            if name.range(of: #"^(redes sociales|minutos|sms|voz|mensajes)\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
                continue
            }
            let label = (item.str("consumptionLabel") ?? "").trimmingCharacters(in: .whitespaces)
            let benefit = (item.str("totalBenefit") ?? "").trimmingCharacters(in: .whitespaces)
            if label.localizedCaseInsensitiveContains("ilimitado") || benefit.localizedCaseInsensitiveContains("ilimitado") {
                unlimited = true
                track(parseDate(item["vigencia"], zone))
                continue
            }

            // "Llevas 6.50 GB de 10.00 GB" -> usado y total. Si no viene así, total + porcentaje.
            let stripped = label.replacingOccurrences(of: #"^llevas\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
            let pair = stripped.components(separatedByRegex: #"\s+de\s+"#)
            let used: Double, total: Double
            if pair.count == 2 {
                used = toMB(pair[0]); total = toMB(pair[1])
            } else {
                let t = toMB(benefit.isEmpty ? label : benefit)
                let pct = [String: Any].number(item["consumption"])
                total = t
                used = (t > 0 && pct != nil) ? t * min(100, max(0, pct!)) / 100 : 0
            }
            let available = max(0, total - used)
            if total > 0 || available > 0 {
                track(parseDate(item["vigencia"], zone))
                buckets.append(BucketUsage(id: name.isEmpty ? "bolton-\(buckets.count)" : name,
                                           name: name.isEmpty ? "Navegación" : name,
                                           consumedMB: used, totalMB: total, availableMB: available))
            }
        }

        // Prepago: si ninguna bolsa trae vigencia, se usa la del saldo.
        let saldos = root.obj("saldos")
        if latest == nil { track(parseDate(saldos?["topupsBalanceExpiration"], zone)) }
        if latest == nil { track(parseDate(saldos?["topupsBalanceExpirationDate"], zone)) }

        if buckets.isEmpty && !unlimited { throw CarrierError.carrier("Sin bolsas de navegación activas en la línea Movistar") }

        let today = DateUtil.startOfDay(now, zone)
        let offering = (root.str("offering") ?? "").trimmingCharacters(in: .whitespaces)
        return UsageEntry(
            timestampMillis: DateUtil.millis(now),
            consumedMB: buckets.reduce(0) { $0 + $1.consumedMB },
            totalMB: buckets.reduce(0) { $0 + $1.totalMB },
            availableMB: buckets.reduce(0) { $0 + $1.availableMB },
            daysLeft: latest.map { max(0, DateUtil.daysBetween(today, $0, zone)) } ?? 0,
            cutoffDate: latest.map { DateUtil.longSpanish($0, zone) } ?? "",
            planName: offering.isEmpty ? (unlimited ? "Movistar Ilimitado" : "Mi Movistar") : offering,
            buckets: buckets,
            updatedAt: DateUtil.time(now, zone),
            mbPerGb: mbPerGb,
            unlimited: unlimited && buckets.isEmpty
        )
    }

    /// "6.50 GB" -> 6656 MB (1 GB = 1024 MB).
    static func toMB(_ text: String) -> Double {
        let clean = text.replacingOccurrences(of: ",", with: "")
        guard let re = try? NSRegularExpression(pattern: #"(\d+(?:\.\d+)?)\s*(KB|MB|GB|TB)"#, options: .caseInsensitive),
              let m = re.firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)),
              let vr = Range(m.range(at: 1), in: clean), let ur = Range(m.range(at: 2), in: clean),
              let value = Double(clean[vr]) else { return 0 }
        switch clean[ur].uppercased() {
        case "TB": return value * 1024 * 1024
        case "GB": return value * 1024
        case "KB": return value / 1024
        default: return value
        }
    }

    /// Acepta "28/10/2026", "2026-10-28", "2026-10-28T…" o milisegundos (número o texto de 11–13 dígitos).
    static func parseDate(_ raw: Any?, _ zone: TimeZone) -> Date? {
        if let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            return DateUtil.startOfDay(DateUtil.date(millis: n.int64Value), zone)
        }
        guard let s = (raw as? String)?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        if (11...13).contains(s.count), s.allSatisfy(\.isASCIIDigitChar), let ms = Int64(s) {
            return DateUtil.startOfDay(DateUtil.date(millis: ms), zone)
        }
        let dmy = s.split(separator: "/")
        if dmy.count == 3, let d = Int(dmy[0]), let m = Int(dmy[1]), let y = Int(dmy[2]), dmy[2].count == 4 {
            return DateUtil.day(y, m, d, zone)
        }
        return DateUtil.parseISODay(s, zone)
    }
}

extension String {
    func components(separatedByRegex pattern: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [self] }
        var result: [String] = []
        var last = startIndex
        for m in re.matches(in: self, range: NSRange(startIndex..., in: self)) {
            guard let r = Range(m.range, in: self) else { continue }
            result.append(String(self[last..<r.lowerBound]))
            last = r.upperBound
        }
        result.append(String(self[last...]))
        return result
    }
}
