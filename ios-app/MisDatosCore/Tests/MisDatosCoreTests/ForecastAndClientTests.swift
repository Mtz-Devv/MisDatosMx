import XCTest
@testable import MisDatosCore

final class ForecastTests: XCTestCase {
    func entry(consumed: Double, available: Double, daysLeft: Int) -> UsageEntry {
        var e = UsageEntry.sample
        e.timestampMillis = DateUtil.millis(fixedNow)
        e.consumedMB = consumed
        e.totalMB = consumed + available
        e.availableMB = available
        e.daysLeft = daysLeft
        return e
    }

    func sample(hoursAgo: Double, _ mb: Double) -> UsageSample {
        UsageSample(timestampMillis: DateUtil.millis(fixedNow.addingTimeInterval(-hoursAgo * 3600)), consumedMB: mb)
    }

    func testRunsOutWithMeasuredRate() {
        // 1000 MB/día durante 2 días; quedan 3000 MB y 10 días -> se acaba en 3 días (22 oct).
        let e = entry(consumed: 5000, available: 3000, daysLeft: 10)
        let f = Forecaster.forecast(e, history: [sample(hoursAgo: 48, 3000)], now: fixedNow, zone: utc)
        XCTAssertEqual(f, .runsOut(DateUtil.day(2026, 10, 22, utc)!))
        XCTAssertEqual(StatusLine.of(e, forecast: f, now: fixedNow, zone: utc), "⚠ Se acaba ~22 oct · hoy 10:09")
    }

    func testEnoughWithinTolerance() {
        // Se acabaría 1 día antes del corte: dentro de la holgura de 2 días.
        let e = entry(consumed: 5000, available: 9000, daysLeft: 10)
        XCTAssertEqual(Forecaster.forecast(e, history: [sample(hoursAgo: 48, 3000)], now: fixedNow, zone: utc), .enough)
    }

    func testIgnoresSamplesFromPreviousCycle() {
        let e = entry(consumed: 100, available: 9000, daysLeft: 29)
        // La muestra de antes tenía más consumo (ciclo anterior) y el ciclo nuevo lleva solo 1 día: sin datos.
        XCTAssertEqual(Forecaster.forecast(e, history: [sample(hoursAgo: 30, 8000)], now: fixedNow, zone: utc), .unknown)
    }

    func testShortHistoryFallsBackToEstimate() {
        // 10 h de historial no bastan; se estima: 9000 MB en 20 días = 450 MB/d, 1000 MB alcanzan 2.2 días < 10 - 2.
        let e = entry(consumed: 9000, available: 1000, daysLeft: 10)
        XCTAssertTrue(Forecaster.forecast(e, history: [sample(hoursAgo: 10, 8800)], now: fixedNow, zone: utc).runsOut)
    }

    func testStaleLabel() {
        var e = entry(consumed: 1, available: 1, daysLeft: 1)
        e.timestampMillis = DateUtil.millis(fixedNow.addingTimeInterval(-4 * 3600))
        XCTAssertEqual(StatusLine.of(e, forecast: .enough, now: fixedNow, zone: utc), "☁ Sin actualizar desde hoy 06:09")
        XCTAssertEqual(StatusLine.of(e, forecast: .enough, now: fixedNow, zone: utc, lastError: "Sin conexión"), "☁ hoy 06:09 · Sin conexión")
    }

    func testFreshnessLabels() {
        let yesterday = DateUtil.millis(fixedNow.addingTimeInterval(-24 * 3600))
        XCTAssertEqual(Freshness.label(yesterday, now: fixedNow, zone: utc), "ayer 10:09")
        let old = DateUtil.millis(fixedNow.addingTimeInterval(-3 * 24 * 3600))
        XCTAssertEqual(Freshness.label(old, now: fixedNow, zone: utc), "16 oct 10:09")
    }

    func testLowData() {
        XCTAssertTrue(LowData.isLow(entry(consumed: 9000, available: 900, daysLeft: 3)))
        XCTAssertFalse(LowData.isLow(entry(consumed: 1000, available: 9000, daysLeft: 3)))
    }

    func testDailyUsage() {
        let day: (Int, Int, Double) -> UsageSample = { d, h, mb in
            UsageSample(timestampMillis: DateUtil.millis(DateUtil.day(2026, 10, d, utc)!.addingTimeInterval(Double(h) * 3600)), consumedMB: mb)
        }
        let samples = [day(16, 9, 1000), day(17, 8, 1200), day(17, 22, 1300), day(19, 9, 200)]
        let days = DailyUsage.fromSamples(samples, today: fixedNow, zone: utc, days: 4)
        XCTAssertEqual(days.map(\.consumedMB), [0, 300, 0, 200]) // 16: primer día; 17: +300; 18: sin foto; 19: ciclo nuevo
    }
}

/// Servidor falso: responde según la ruta y registra cada petición.
final class FakeHTTP: HTTPClient, @unchecked Sendable {
    var routes: [String: (Int, String, [String: String])] = [:]
    var requests: [URLRequest] = []
    var failNetworkOn: Set<String> = []

    func send(_ request: URLRequest, followRedirects: Bool) async throws -> HTTPResponse {
        requests.append(request)
        let path = request.url!.path
        if failNetworkOn.contains(path) { throw CarrierError.network("sin red") }
        guard let (status, body, headers) = routes[path] else { return HTTPResponse(status: 404, headers: [:], body: Data()) }
        return HTTPResponse(status: status, headers: headers, body: Data(body.utf8))
    }

    func paths() -> [String] { requests.map { $0.url!.path } }
}

final class TelcelClientTests: XCTestCase {
    func client(_ http: FakeHTTP) -> TelcelClient {
        var ep = TelcelEndpoints()
        ep.login = URL(string: "https://fake/login")!
        ep.token = URL(string: "https://fake/token")!
        ep.home = URL(string: "https://fake/home")!
        ep.revoke = URL(string: "https://fake/revoke")!
        ep.portal = URL(string: "https://fake")!
        ep.oidc = URL(string: "https://fake/oidc")!
        return TelcelClient(endpoints: ep, makeHTTP: { http })
    }

    let tokens = #"{"tokenResponse":{"tokens":[{"id":"token:mit","access_token":"m"},{"id":"token:b2f","access_token":"b2f-inventado"}]}}"#

    func testHappyPathRevokesAtTheEnd() async throws {
        let http = FakeHTTP()
        http.routes = ["/login": (200, #"{"token":"sso-inventado"}"#, [:]), "/token": (200, tokens, [:]),
                       "/home": (200, HomeFlowParserTests.fixture, [:]), "/revoke": (200, "{}", [:])]
        let e = try await client(http).fetchUsage(phone: "55 1234 5678", password: "contraseña inventada")
        XCTAssertEqual(e.totalMB, 15000)
        XCTAssertEqual(http.paths(), ["/login", "/token", "/home", "/revoke"])
        XCTAssertEqual(http.requests[2].value(forHTTPHeaderField: "Authorization"), "Bearer b2f-inventado")
        let body = String(decoding: http.requests[0].httpBody!, as: UTF8.self)
        XCTAssertTrue(body.contains("pB64=Y29udHJhc2XDsWFpbnZlbnRhZGE%3D")) // sin espacios, Base64
        XCTAssertTrue(body.contains("telcel-pass=contrase%C3%B1a+inventada"))
    }

    func testRevokesEvenWhenHomeFails() async {
        let http = FakeHTTP()
        http.routes = ["/login": (200, #"{"token":"sso"}"#, [:]), "/token": (200, tokens, [:]),
                       "/home": (500, "", [:]), "/revoke": (200, "{}", [:])]
        do {
            _ = try await client(http).fetchUsage(phone: "5512345678", password: "x")
            XCTFail("debió fallar")
        } catch {}
        XCTAssertEqual(http.paths().last, "/revoke")
    }

    func testWrongPasswordDoesNotTryOIDC() async {
        let http = FakeHTTP()
        http.routes = ["/login": (200, #"{"error":{"description":"Contraseña incorrecta"}}"#, [:])]
        do {
            _ = try await client(http).fetchUsage(phone: "5512345678", password: "x")
            XCTFail("debió fallar")
        } catch {
            XCTAssertEqual(error as? CarrierError, .invalidCredentials("Contraseña incorrecta"))
        }
        XCTAssertEqual(http.paths(), ["/login"])
    }

    func testEmptyLoginFallsBackToOIDCOnce() async throws {
        let http = FakeHTTP()
        http.routes = ["/login": (200, "", [:]),
                       "/oidc/authorize": (302, "", ["Location": "https://cb/?code=abc&state=x"]),
                       "/oidc/token": (200, #"{"access_token":"sso-oidc"}"#, [:]),
                       "/token": (200, tokens, [:]), "/home": (200, HomeFlowParserTests.fixture, [:]), "/revoke": (200, "{}", [:])]
        _ = try await client(http).fetchUsage(phone: "5512345678", password: "x")
        XCTAssertEqual(http.paths(), ["/login", "/oidc/authorize", "/oidc/token", "/token", "/home", "/revoke"])
        XCTAssertEqual(http.requests[1].value(forHTTPHeaderField: "USERNAME"), "525512345678")
    }

    func testRotatedBasicKeyIsFetchedOnceAndCached() async throws {
        let http = FakeHTTP()
        let keys = InMemoryKeyCache()
        var ep = client(http).endpoints
        ep.portal = URL(string: "https://fake/portal")!
        http.routes = ["/login": (200, #"{"token":"sso"}"#, [:]), "/home": (200, HomeFlowParserTests.fixture, [:]),
                       "/revoke": (200, "{}", [:]), "/token": (401, #"{"message":"Unauthorized"}"#, [:]),
                       "/portal/mitelcel/login": (200, #"<script src="/assets/index-abc.js"></script>"#, [:]),
                       "/portal/assets/index-abc.js": (200, #"MTL_AUTHORIZATION_BASIC:"bnVldmE=""#, [:])]
        let c = TelcelClient(endpoints: ep, keys: keys, makeHTTP: { http })
        // Con la llave conocida falla; con la nueva tampoco (servidor falso), así que se propaga el error.
        do { _ = try await c.fetchUsage(phone: "5512345678", password: "x"); XCTFail() } catch {}
        XCTAssertEqual(http.paths().filter { $0 == "/token" }.count, 2) // conocida + nueva, nunca en bucle
        XCTAssertEqual(http.requests.last { $0.url!.path == "/token" }?.value(forHTTPHeaderField: "Authorization"), "Basic bnVldmE=")
        XCTAssertEqual(http.paths().last, "/revoke")
    }
}

final class BaitAndMovistarClientTests: XCTestCase {
    func testBaitLoginConsumoAndLogout() async throws {
        let http = FakeHTTP()
        http.routes = [
            "/conn/page/api/bait/api/aplicacion/acceso": (200, #"{"success":true,"access":"tok-bait-inventado"}"#, [:]),
            "/conn/page/api/app/consumoV3": (200, BaitParserTests.fixture, [:]),
        ]
        let e = try await BaitClient(baseURL: URL(string: "https://fake")!, http: http, clock: { fixedNow })
            .fetchUsage(phone: "5512345678", password: "pass-inventada")
        XCTAssertEqual(e.totalMB, 25600)
        XCTAssertEqual(http.paths(), [
            "/conn/page/api/bait/api/aplicacion/acceso",
            "/conn/page/api/app/consumoV3",
            "/conn/page/api/bait/api/aplicacion/acceso",
        ])
        XCTAssertEqual(http.requests[1].value(forHTTPHeaderField: "ordServicio"), BaitClient.ordenarisKey)
        let logoutBody = JSON.object(http.requests[2].httpBody!)
        XCTAssertEqual(logoutBody?.str("operacion"), "logout")
        XCTAssertEqual(logoutBody?.str("access"), "tok-bait-inventado")
    }

    func testBaitMissingPasswordIsInvalidCredentials() async {
        let http = FakeHTTP()
        do {
            _ = try await BaitClient(baseURL: URL(string: "https://fake")!, http: http)
                .fetchUsage(phone: "5512345678", password: nil)
            XCTFail("debió fallar")
        } catch {
            guard case .invalidCredentials = error as? CarrierError else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(http.requests.isEmpty)
    }

    func testMovistarExpiredSessionIsNotRetried() async {
        let http = FakeHTTP()
        http.routes = ["/consumptions-controller/datos-iniciales": (401, #"{"response":"401"}"#, [:])]
        do {
            _ = try await MovistarClient(baseURL: URL(string: "https://fake")!, http: http).fetchUsage(phone: "", password: "p_id")
            XCTFail()
        } catch {
            guard case .sessionExpired = error as? CarrierError else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(http.requests.count, 1)
        XCTAssertEqual(http.requests[0].value(forHTTPHeaderField: "Authorization"), "p_id")
    }

    func testMovistarDecryptsContent() async throws {
        let http = FakeHTTP()
        let content = try MovistarCrypto.encrypt(MovistarTests.plain, guardKey: MovistarClient.fallbackGuardKey)
        http.routes = ["/consumptions-controller/datos-iniciales": (200, JSON.string(["content": content]), [:])]
        let keys = InMemoryKeyCache()
        keys.put(MovistarClient.guardKeyName, MovistarClient.fallbackGuardKey)
        let e = try await MovistarClient(baseURL: URL(string: "https://fake")!, http: http, keys: keys).fetchUsage(phone: "", password: "tok")
        XCTAssertEqual(e.totalMB, 10240)
    }
}

final class ATTClientTests: XCTestCase {
    func testFullFlowEncryptsAndLogsOut() async throws {
        let sk = "aaaabbbbccccddddeeeeffff"
        let http = FakeHTTP()
        func enc(_ s: String) -> String { JSON.string(["encrypted_data": try! CryptoJSAES.encrypt(s, passphrase: sk)]) }
        let balances = #"{"userBalances":[{"ServicePlan":{"ProductRatePlanName":"Plan","ProductRatePlanID":"1","remainCutOffDays":"5","allowances":[{"AllowanceID":"1","AllowanceDescription":"Datos","UnitType":"MBytes","Quota":"2048","RemainingQuota":"1024","UtilizedQuota":"1024","Unlimited":"N","EndTime":"2026-10-24T23:59:59"}]}}]}"#
        http.routes = ["/": (200, "<meta name=\"__sk\" content=\"\(sk)\">", [:]),
                       "/api/auth/login": (200, enc(#"{"statusMessage":"LOGIN_SUCCESS","token":"jwt","userInfo":{"subscriber_type":"postpaid"}}"#), [:]),
                       "/api/users/fetchUserBalances": (200, enc(balances), [:]),
                       "/api/auth/logoutWithMigration": (200, "{}", [:])]
        let e = try await ATTClient(baseURL: URL(string: "https://fake/")!, makeHTTP: { http }, clock: { fixedNow })
            .fetchUsage(phone: "5512345678", password: "inventada")
        XCTAssertEqual(e.totalMB, 2048)
        XCTAssertEqual(http.paths(), ["/", "/api/auth/login", "/api/users/fetchUserBalances", "/api/auth/logoutWithMigration"])

        // El login va cifrado con __sk y la contraseña, además, con la llave estática.
        let loginBody = JSON.object(http.requests[1].httpBody!)!
        let inner = JSON.object(try CryptoJSAES.decrypt(loginBody.str("encrypted_data")!, passphrase: sk))!
        XCTAssertEqual(inner.str("msisdn"), "5512345678")
        XCTAssertEqual(try CryptoJSAES.decrypt(inner.str("encrypted_password")!, passphrase: ATTClient.passwordKey), "inventada")
        XCTAssertEqual(http.requests[1].value(forHTTPHeaderField: "X-Crypto-Channel"), "session")

        // El token viaja cifrado: Bearer AES(JSON.stringify(token)).
        let bearer = http.requests[2].value(forHTTPHeaderField: "Authorization")!.replacingOccurrences(of: "Bearer ", with: "")
        XCTAssertEqual(try CryptoJSAES.decrypt(bearer, passphrase: sk), #""jwt""#)
    }

    func testWebSessionSkipsLoginAndLogoutAndHandlesAmdocsPrepaid() async throws {
        let sk = "3a3349dae2b56a533a32c604"
        let authTokenInStorage = try CryptoJSAES.encrypt(JSON.string("jwt-web-session"), passphrase: sk)
        let sessionSecret = try XCTUnwrap(ATTClient.encodeWebSession(
            authTokenEncrypted: authTokenInStorage,
            sessionKey: sk,
            userInfoJSON: #"{"subscriber_type":99}"#
        ))
        XCTAssertTrue(ATTClient.hasValidStoredSession(sessionSecret))
        XCTAssertFalse(ATTClient.hasValidStoredSession("contraseña-antigua"))

        let http = FakeHTTP()
        // Doble serialización JSON como el servidor real de AT&T.
        let balancesInner = #"{"userBalances":[{"ServicePlan":{"ProductRatePlanName":"AT&T Más","remainCutOffDays":"7","allowances":[{"AllowanceID":"1","AllowanceDescription":"Datos","UnitType":"MBytes","Quota":"4096","RemainingQuota":"3072","UtilizedQuota":"1024","Unlimited":"N","EndTime":"2026-10-26T23:59:59"}]}}]}"#
        let doubleEncrypted = JSON.string(["encrypted_data": try CryptoJSAES.encrypt(JSON.string(balancesInner), passphrase: sk)])
        http.routes = [
            "/": (200, "<meta name=\"__sk\" content=\"\(sk)\">", [:]),
            "/api/users/fetchUserBalances": (200, doubleEncrypted, [:]),
        ]
        let e = try await ATTClient(baseURL: URL(string: "https://fake/")!, makeHTTP: { http }, clock: { fixedNow })
            .fetchUsage(phone: "5512345678", password: sessionSecret)
        XCTAssertEqual(e.totalMB, 4096)
        XCTAssertEqual(e.availableMB, 3072)
        // Solo GET / y POST /api/users/fetchUserBalances: sin /api/auth/login ni /api/auth/logoutWithMigration.
        XCTAssertEqual(http.paths(), ["/", "/api/users/fetchUserBalances"])
        let sentBody = try XCTUnwrap(ATTClient.decodeResponse(http.requests[1].httpBody!, key: sk))
        // Amdocs prepago (99) envía subscriber_type = "postpaid".
        XCTAssertEqual(sentBody.str("subscriber_type"), "postpaid")
    }

    func testComparteloFetchesSmartLimitGetShareWhenServicePlanHasNoDataAllowances() async throws {
        let sk = "3a3349dae2b56a533a32c604"
        let authTokenInStorage = try CryptoJSAES.encrypt(JSON.string("jwt-compartelo"), passphrase: sk)
        let sessionSecret = try XCTUnwrap(ATTClient.encodeWebSession(
            authTokenEncrypted: authTokenInStorage,
            sessionKey: sk,
            userInfoJSON: #"{"subscriber_type":2}"#
        ))
        let http = FakeHTTP()
        let servicePlanOnlyVoice = #"{"userBalances":[{"ServicePlan":{"ProductRatePlanName":"AT&T Compártelo","ProductRatePlanID":"999","remainCutOffDays":"14","allowances":[{"AllowanceID":"999","FriendlyName":"Minutos","AllowanceDescription":"Minutos","UnitType":"minutos","Quota":"1","RemainingQuota":"1","Unlimited":"Y","EndTime":"2026-11-02T23:59:59"}]}}]}"#
        let shareBody = #"{"data":[{"Container":[{"name":"Internet","inclMgBucket":"20.00","disMgBucket":"12.50"}]}]}"#
        http.routes = [
            "/": (200, "<meta name=\"__sk\" content=\"\(sk)\">", [:]),
            "/api/users/fetchUserBalances": (200, JSON.string(["encrypted_data": try CryptoJSAES.encrypt(JSON.string(servicePlanOnlyVoice), passphrase: sk)]), [:]),
            "/api/att/smart-limit/get-share": (200, JSON.string(["encrypted_data": try CryptoJSAES.encrypt(JSON.string(shareBody), passphrase: sk)]), [:]),
        ]
        let e = try await ATTClient(baseURL: URL(string: "https://fake/")!, makeHTTP: { http }, clock: { fixedNow })
            .fetchUsage(phone: "5512345678", password: sessionSecret)
        XCTAssertEqual(e.totalMB, 20480)
        XCTAssertEqual(e.availableMB, 12800)
        XCTAssertEqual(e.daysLeft, 14)
        XCTAssertEqual(e.cutoffDate, "2 de noviembre")
        XCTAssertEqual(e.planName, "AT&T Compártelo")
    }

    func testBotProtection403ReportsSessionExpired() async {
        let sk = "k"
        let http = FakeHTTP()
        http.routes = [
            "/": (200, "<meta name=\"__sk\" content=\"\(sk)\">", [:]),
            "/api/auth/login": (403, "The requested URL was rejected for Bot Protection.", [:]),
        ]
        do {
            _ = try await ATTClient(baseURL: URL(string: "https://fake/")!, makeHTTP: { http }).fetchUsage(phone: "5512345678", password: "pass")
            XCTFail()
        } catch {
            guard case .sessionExpired = error as? CarrierError else { return XCTFail("\(error)") }
        }
    }

    func testRejectedLoginIsInvalidCredentials() async {
        let sk = "k"
        let http = FakeHTTP()
        http.routes = ["/": (200, "<meta name=\"__sk\" content=\"\(sk)\">", [:]),
                       "/api/auth/login": (200, JSON.string(["encrypted_data": try! CryptoJSAES.encrypt(#"{"statusMessage":"INVALID_CREDENTIALS"}"#, passphrase: sk)]), [:])]
        do {
            _ = try await ATTClient(baseURL: URL(string: "https://fake/")!, makeHTTP: { http }).fetchUsage(phone: "5512345678", password: "x")
            XCTFail()
        } catch {
            guard case .invalidCredentials = error as? CarrierError else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(http.paths(), ["/", "/api/auth/login"]) // sin reintentos
    }
}

final class RepositoryTests: XCTestCase {
    struct CountingProvider: UsageProvider {
        let counter: Counter
        let error: CarrierError?
        func fetchUsage(phone: String, password: String?) async throws -> UsageEntry {
            counter.increment()
            if let error { throw error }
            return UsageEntry.sample
        }
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func increment() { lock.withLock { n += 1 } }
        var value: Int { lock.withLock { n } }
    }

    func makeRepo(_ error: CarrierError?, _ counter: Counter) throws -> (UsageRepository, String) {
        let defaults = UserDefaults(suiteName: "test-\(UUID().uuidString)")!
        let accounts = AccountStore(defaults: defaults, secrets: InMemorySecretStore())
        let acc = try accounts.save(Account(alias: "Prueba", phone: "5512345678", carrier: .telcel), secret: "inventada")
        let repo = UsageRepository(accounts: accounts, cache: UsageCache(defaults: defaults), history: UsageHistoryStore(defaults: defaults),
                                   providers: { _ in CountingProvider(counter: counter, error: error) }, processLock: nil, networkRetryDelay: 0)
        return (repo, acc.id)
    }

    func testCredentialErrorsAreNeverRetried() async throws {
        let counter = Counter()
        let (repo, id) = try makeRepo(.invalidCredentials("mala"), counter)
        let r = await repo.refresh(id, minAge: 0)
        XCTAssertEqual(counter.value, 1)
        XCTAssertFalse(r.retryable)
        XCTAssertEqual(repo.cache.lastError(id), "Revisa la contraseña")
    }

    func testNetworkErrorsAreRetriedOnce() async throws {
        let counter = Counter()
        let (repo, id) = try makeRepo(.network("x"), counter)
        let r = await repo.refresh(id, minAge: 0)
        XCTAssertEqual(counter.value, 2)
        XCTAssertTrue(r.retryable)
    }

    func testFreshCacheSkipsNetwork() async throws {
        let counter = Counter()
        let (repo, id) = try makeRepo(nil, counter)
        _ = await repo.refresh(id, minAge: 0)
        let r = await repo.refresh(id, minAge: 1800)
        XCTAssertEqual(counter.value, 1)
        XCTAssertTrue(r.entry.isCached)
        XCTAssertEqual(repo.history.samples(id).count, 1)
    }

    func testConcurrentRefreshesRunOneByOne() async throws {
        final class Gate: @unchecked Sendable { let lock = NSLock(); var active = 0; var maxActive = 0 }
        struct SlowProvider: UsageProvider {
            let gate: Gate
            func fetchUsage(phone: String, password: String?) async throws -> UsageEntry {
                gate.lock.withLock { gate.active += 1; gate.maxActive = max(gate.maxActive, gate.active) }
                try await Task.sleep(nanoseconds: 50_000_000)
                gate.lock.withLock { gate.active -= 1 }
                return .sample
            }
        }
        let gate = Gate()
        let defaults = UserDefaults(suiteName: "test-\(UUID().uuidString)")!
        let accounts = AccountStore(defaults: defaults, secrets: InMemorySecretStore())
        let ids = try (0..<3).map { try accounts.save(Account(alias: "L\($0)", phone: "551234567\($0)", carrier: .bait), secret: "pass\($0)").id }
        let repo = UsageRepository(accounts: accounts, cache: UsageCache(defaults: defaults), history: UsageHistoryStore(defaults: defaults),
                                   providers: { _ in SlowProvider(gate: gate) }, processLock: nil)
        await withTaskGroup(of: Void.self) { g in for id in ids { g.addTask { _ = await repo.refresh(id, minAge: 0) } } }
        XCTAssertEqual(gate.maxActive, 1)
    }

    func testMissingPasswordIsRejected() {
        let accounts = AccountStore(defaults: UserDefaults(suiteName: "t-\(UUID())")!, secrets: InMemorySecretStore())
        XCTAssertThrowsError(try accounts.save(Account(alias: "a", phone: "5512345678", carrier: .att), secret: ""))
        XCTAssertThrowsError(try accounts.save(Account(alias: "b", phone: "5512345678", carrier: .bait), secret: ""))
    }

    func testMovistarWebPasswordStoredSeparatelyAndDeletedWithAccount() throws {
        let accounts = AccountStore(defaults: UserDefaults(suiteName: "t-\(UUID())")!, secrets: InMemorySecretStore())
        let mov = try accounts.save(Account(alias: "Mov", phone: "5512345678", carrier: .movistar), secret: "p_id_inicial")
        try accounts.saveWebPassword(mov.id, "mi-pass-movistar")
        XCTAssertEqual(accounts.secret(mov.id), "p_id_inicial")
        XCTAssertEqual(accounts.webPassword(mov.id), "mi-pass-movistar")

        // Dejar la contraseña en blanco al editar conserva la anterior.
        try accounts.saveWebPassword(mov.id, "")
        XCTAssertEqual(accounts.webPassword(mov.id), "mi-pass-movistar")

        // Al renovar el token `p_id`, la contraseña web sigue intacta.
        try accounts.updateSecret(mov.id, "p_id_renovado")
        XCTAssertEqual(accounts.secret(mov.id), "p_id_renovado")
        XCTAssertEqual(accounts.webPassword(mov.id), "mi-pass-movistar")

        // Si el usuario cambia la línea a otra compañía (ej. Bait), se limpia la contraseña web de Movistar.
        try accounts.save(Account(id: mov.id, alias: "Mov", phone: "5512345678", carrier: .bait), secret: "pass-bait")
        XCTAssertNil(accounts.webPassword(mov.id))

        // Al borrar la línea, se borran ambos del Keychain.
        accounts.delete(mov.id)
        XCTAssertNil(accounts.secret(mov.id))
        XCTAssertNil(accounts.webPassword(mov.id))
    }
}
