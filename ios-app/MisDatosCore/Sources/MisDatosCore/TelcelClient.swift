import Foundation

/// URLs de los servicios. Se inyectan para poder probar el cliente con un servidor falso.
public struct TelcelEndpoints: Sendable {
    public var login = URL(string: "https://wbl.telcel-id.com:8443/login")!
    public var token = URL(string: "https://mi-telcel.smapps.mx/security/1.0.0/v2/token")!
    public var home = URL(string: "https://api.journeys.telcel.wavebybemobi.com/api/components/flow/home")!
    public var revoke = URL(string: "https://dev.smapps.mx:9000/sso/revoke")!
    /// Portal web: de su JavaScript se lee la llave Basic vigente si Telcel la rota.
    public var portal = URL(string: "https://www.mitelcel.com")!
    /// Login alterno (OIDC) cuando el antibots F5 deja vacía la respuesta del login.
    public var oidc = URL(string: "https://www.mitelcel.com/oid-authorize-prod")!
    public init() {}
}

/// Flujo de 4 pasos: WebLogin SSO (u OIDC de respaldo) -> JWT B2F -> Wave B2F Home -> revocar SSO.
/// La revocación corre SIEMPRE, aunque algo falle (Telcel bloquea sesiones concurrentes).
public struct TelcelClient: UsageProvider {
    public static let basicKeyName = "telcel_basic"
    /// Credencial pública de la app web Mi Telcel (viene embebida en su JS; no es tuya).
    static let mtlBasic = "bXRwc2VydmljZXM6NyQ4N3JmRnN3ZSQyMV8="
    /// Cliente público OIDC de la app Mi Telcel (viene en su código).
    static let oidcClientId = "31f419f6-5446-4e7e-a275-daf60f568698"
    static let oidcRedirectURI = "https://mtl.smapps.mx:1333/sso/callback"
    static let mobileUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    let endpoints: TelcelEndpoints
    let keys: KeyCache
    /// Crea un cliente HTTP nuevo por consulta (cookies solo en memoria, como la sesión "ephemeral").
    let makeHTTP: @Sendable () -> HTTPClient

    public init(endpoints: TelcelEndpoints = TelcelEndpoints(), keys: KeyCache = InMemoryKeyCache(),
                makeHTTP: @escaping @Sendable () -> HTTPClient = { URLSessionHTTPClient() }) {
        self.endpoints = endpoints
        self.keys = keys
        self.makeHTTP = makeHTTP
    }

    public func fetchUsage(phone rawPhone: String, password: String?) async throws -> UsageEntry {
        let phone = Phone.normalize(rawPhone)
        guard phone.count == 10, let password, !password.isEmpty else {
            throw CarrierError.carrier("Configura un número a 10 dígitos y tu contraseña")
        }
        let http = makeHTTP()
        let ssoToken = try await login(http, phone, password)
        let result: Result<UsageEntry, Error>
        do {
            let b2f = try await exchangeTokenWithFreshKey(http, phone, ssoToken)
            let home = try await fetchHome(http, phone, b2f)
            result = .success(try HomeFlowParser.parse(home))
        } catch {
            result = .failure(error)
        }
        // "finally": siempre revocar, haya salido bien o mal. Sus errores se ignoran.
        try? await revoke(http, ssoToken)
        return try result.get()
    }

    /// - Con token: listo.
    /// - Con objeto `error`: contraseña mala. NO se intenta OIDC (dos intentos fallidos acercan el bloqueo).
    /// - Vacío o no-JSON: lo bloqueó el antibots, se intenta UNA vez el login OIDC.
    private func login(_ http: HTTPClient, _ phone: String, _ password: String) async throws -> String {
        let json = try await webLogin(http, phone, password)
        if let token = json?.str("token") { return token }
        if let error = json?.obj("error") {
            throw CarrierError.invalidCredentials(error.str("description") ?? "Número o contraseña incorrectos")
        }
        return try await oidcLogin(http, phone, password)
    }

    private func webLogin(_ http: HTTPClient, _ phone: String, _ password: String) async throws -> [String: Any]? {
        let noSpaces = password.replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
        let passB64 = Data(noSpaces.utf8).base64EncodedString()
        let body = [
            "username=\(Form.encode(phone))",
            "telcel-pass=\(Form.encode(password))",
            "sitedomain=https://www.mitelcel.com",
            "CCode=52",
            "Type=MSISDN",
            "Invocation=iFrame",
            "MSISDN=\(Form.encode(phone))",
            "Source=",
            "pB64=\(Form.encode(passB64))",
            "url=https://wbl.telcel-id.com:8443",
        ].joined(separator: "&")

        var req = URLRequest(url: endpoints.login)
        req.httpMethod = "POST"
        req.setValue("https://wbl.telcel-id.com:8443", forHTTPHeaderField: "Origin")
        req.setValue("https://wbl.telcel-id.com:8443/login?sitedomain=https://www.mitelcel.com&CCode=52&Type=MSISDN&Invocation=iFrame",
                     forHTTPHeaderField: "Referer")
        req.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        req.setValue(Self.mobileUA, forHTTPHeaderField: "User-Agent")
        req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(body.utf8)
        return JSON.object(try await http.send(req).body)
    }

    /// Login OIDC de la app oficial: authorize (usuario y contraseña en headers) -> `code` -> token.
    private func oidcLogin(_ http: HTTPClient, _ phone: String, _ password: String) async throws -> String {
        var comps = URLComponents(url: endpoints.oidc.appendingPathComponent("authorize"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [
            .init(name: "client_id", value: Self.oidcClientId),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: "openid"),
            .init(name: "redirect_uri", value: Self.oidcRedirectURI),
            .init(name: "acr_values", value: "1"),
            .init(name: "state", value: "M1T3c3L"),
            .init(name: "nonce", value: "MiTelcel7007"),
        ]
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: ":", with: "%3A")
            .replacingOccurrences(of: "/", with: "%2F")
        var req = URLRequest(url: comps.url!)
        req.setValue("52\(phone)", forHTTPHeaderField: "USERNAME")
        req.setValue(password, forHTTPHeaderField: "PASSWORD")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("UTF-8", forHTTPHeaderField: "Accept-Charset")
        req.setValue(Self.mobileUA, forHTTPHeaderField: "User-Agent")

        // Sin seguir redirecciones: el `code` viene en el Location del 302.
        let resp = try await http.send(req, followRedirects: false)
        if resp.status == 401 || resp.status == 403 { throw CarrierError.invalidCredentials("Número o contraseña incorrectos") }
        if resp.status >= 400 { throw CarrierError.loginBlocked("Telcel rechazó el inicio de sesión (HTTP \(resp.status))") }
        let location = resp.header("x-oidc-redirect-location") ?? resp.header("Location") ?? resp.text

        guard let code = location.firstMatch(#"(?:^|[?&])code=([^&\s"]+)"#) else {
            if location.contains("error=") { throw CarrierError.invalidCredentials("Número o contraseña incorrectos") }
            throw CarrierError.loginBlocked("Telcel no devolvió el código de inicio de sesión")
        }

        var tokenReq = URLRequest(url: endpoints.oidc.appendingPathComponent("token"))
        tokenReq.httpMethod = "POST"
        tokenReq.setValue("application/json", forHTTPHeaderField: "Accept")
        tokenReq.setValue(Self.mobileUA, forHTTPHeaderField: "User-Agent")
        tokenReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        tokenReq.httpBody = Data([
            "grant_type=authorization_code",
            "redirect_uri=\(Form.encode(Self.oidcRedirectURI))",
            "client_id=\(Self.oidcClientId)",
            "code=\(Form.encode(code.removingPercentEncoding ?? code))",
        ].joined(separator: "&").utf8)
        let json = try await executeJSON(http, tokenReq, step: "login OIDC")
        guard let token = json.str("access_token") ?? json.str("token") else { throw CarrierError.carrier("No se obtuvo token SSO") }
        return token
    }

    /// Intenta con la llave Basic conocida; si Telcel la rechaza, lee la actual del portal y reintenta UNA vez.
    private func exchangeTokenWithFreshKey(_ http: HTTPClient, _ phone: String, _ sso: String) async throws -> String {
        let known = keys.get(Self.basicKeyName) ?? Self.mtlBasic
        do {
            return try await exchangeToken(http, phone, sso, known)
        } catch let error as CarrierError where !error.isRetryable {
            guard let fresh = try? await fetchBasicFromPortal(http), fresh != known else { throw error }
            let token = try await exchangeToken(http, phone, sso, fresh)
            keys.put(Self.basicKeyName, fresh)
            return token
        }
    }

    /// Portal -> /assets/index-*.js -> MTL_AUTHORIZATION_BASIC:"…"
    private func fetchBasicFromPortal(_ http: HTTPClient) async throws -> String? {
        var req = URLRequest(url: endpoints.portal.appendingPathComponent("mitelcel/login"))
        req.setValue(Self.mobileUA, forHTTPHeaderField: "User-Agent")
        let html = try await http.send(req)
        guard html.status == 200, let script = html.text.firstMatch(#"src="(/assets/index-[^"]+\.js)""#),
              let url = URL(string: endpoints.portal.absoluteString + script) else { return nil }
        var jsReq = URLRequest(url: url)
        jsReq.setValue(Self.mobileUA, forHTTPHeaderField: "User-Agent")
        let js = try await http.send(jsReq)
        guard js.status == 200 else { return nil }
        return js.text.firstMatch(#"MTL_AUTHORIZATION_BASIC\s*:\s*"([^"]+)""#)
    }

    private func exchangeToken(_ http: HTTPClient, _ phone: String, _ sso: String, _ basic: String) async throws -> String {
        var comps = URLComponents(url: endpoints.token, resolvingAgainstBaseURL: false)!
        comps.queryItems = [.init(name: "user", value: phone), .init(name: "token", value: sso)]
        // "+" y "=" del JWT deben ir codificados en la query.
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var req = URLRequest(url: comps.url!)
        for (k, v) in [
            ("Authorization", "Basic \(basic)"), ("scope", "token:mit|token:b2f"), ("Accept", "application/json"),
            ("Content-Type", "application/json"), ("App-Version", "0.14"), ("Code-Version", "38"), ("Device-Id", "DSK"),
            ("tipoRequest", "1"), ("Os", "WEB"), ("Os-Version", "13"), ("X-Channel", "web-browser"), ("User-Agent", "ktor-client"),
        ] { req.setValue(v, forHTTPHeaderField: k) }

        let json = try await executeJSON(http, req, step: "token")
        let tokens = json.obj("tokenResponse")?.arr("tokens")?.compactMap { $0 as? [String: Any] }
        guard let b2f = tokens?.first(where: { $0.str("id") == "token:b2f" })?.str("access_token") else {
            throw CarrierError.carrier(json.str("message") ?? "No se obtuvo token:b2f")
        }
        return b2f
    }

    private func fetchHome(_ http: HTTPClient, _ phone: String, _ b2f: String) async throws -> Data {
        var comps = URLComponents(url: endpoints.home, resolvingAgainstBaseURL: false)!
        comps.queryItems = [.init(name: "externalCode", value: "52\(phone)")]
        var req = URLRequest(url: comps.url!)
        for (k, v) in [
            ("Authorization", "Bearer \(b2f)"), ("Accept", "application/json"), ("Content-Type", "application/json"),
            ("X-Is-iPad", "false"), ("x-wave-sdk", "WEB"), ("x-wave-device", "iPhone"), ("x-wave-device-type", "mobile"),
            ("x-wave-os", "iOS-web"), ("x-wave-os-version", "18.0"), ("User-Agent", Self.mobileUA),
        ] { req.setValue(v, forHTTPHeaderField: k) }
        let resp = try await http.send(req)
        guard resp.status == 200 else { throw CarrierError.carrier("Telcel respondió HTTP \(resp.status) al consultar consumo") }
        guard !resp.body.isEmpty else { throw CarrierError.carrier("Respuesta vacía de Telcel") }
        return resp.body
    }

    private func revoke(_ http: HTTPClient, _ sso: String) async throws {
        var req = URLRequest(url: endpoints.revoke)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = Data("token=\(Form.encode(sso))&token_type=revoke".utf8)
        _ = try await http.send(req)
    }

    private func executeJSON(_ http: HTTPClient, _ req: URLRequest, step: String) async throws -> [String: Any] {
        let resp = try await http.send(req)
        guard let json = JSON.object(resp.body) else {
            throw CarrierError.carrier("Respuesta inesperada en paso '\(step)' (HTTP \(resp.status))")
        }
        return json
    }
}
