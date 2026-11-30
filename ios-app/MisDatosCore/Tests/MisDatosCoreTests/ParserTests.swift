import XCTest
@testable import MisDatosCore

// Todos los fixtures son INVENTADOS: nunca credenciales ni datos reales.
let utc = TimeZone(identifier: "UTC")!
let fixedNow = DateUtil.day(2026, 10, 19, utc)!.addingTimeInterval(10 * 3600 + 9 * 60) // 19 oct 2026 10:09 UTC

final class UsageEntryTests: XCTestCase {
    func testDerivedTextsMatchAndroid() {
        let e = UsageEntry.sample
        XCTAssertEqual(e.remainingText, "5.47 GB")
        XCTAssertEqual(e.totalText, "15.0 GB")
        XCTAssertEqual(e.dailyLine, "● 608 MB/d")
        XCTAssertEqual(e.spentLine, "● 9.50 GB (63%)")
        XCTAssertEqual(e.daysLeftText, "9 días")
        XCTAssertEqual(e.shortCutoffDate, "28 oct")
        XCTAssertEqual(e.subtitleText, "libres de 15.0 GB")
    }

    func testOneDayAndGbPerDay() {
        var e = UsageEntry.sample
        e.daysLeft = 1
        XCTAssertEqual(e.daysLeftText, "1 día")
        XCTAssertEqual(e.dailyAllowanceText, "5.47 GB/d")
    }

    func testBinaryGigabytes() {
        var e = UsageEntry.sample
        e.mbPerGb = 1024
        e.availableMB = 5120
        XCTAssertEqual(e.remainingText, "5.00 GB")
    }

    func testUnlimited() {
        var e = UsageEntry.sample
        e.unlimited = true
        XCTAssertEqual(e.remainingText, "Ilimitado")
        XCTAssertEqual(e.spentLine, "● Ilimitado")
        XCTAssertEqual(e.dailyLine, "● Sin límite")
    }

    func testCodableRoundTrip() throws {
        let data = try JSONEncoder().encode(UsageEntry.sample)
        XCTAssertEqual(try JSONDecoder().decode(UsageEntry.self, from: data), UsageEntry.sample)
    }

    func testPhoneNormalize() {
        XCTAssertEqual(Phone.normalize("+52 (55) 1234-5678"), "5512345678")
    }
}

final class HomeFlowParserTests: XCTestCase {
    static let fixture = """
    {"blocks":{"id":"root","children":[
      {"id":"text-plan-name","config":{"value":"Plan Inventado 4"}},
      {"id":"plan-details-row-template-col-2-0-0","config":{"value":"28 de octubre"}},
      {"id":"tabs-plans-v2-limited-cutoff-message-0-0-0","config":{"segments":[{"text":"Faltan "},{"text":"9"},{"text":" días"}]}},
      {"id":"tabs-plans-v2-plan-name-0-0-0","config":{"value":"Datos de mi plan"}},
      {"id":"tabs-plans-v2-total-data-value-0-0-0","config":{"value":"10"}},
      {"id":"tabs-plans-v2-total-data-unit-0-0-0","config":{"value":"GB"}},
      {"id":"tabs-plans-v2-used-data-value-0-0-0","config":{"value":"9.5"}},
      {"id":"tabs-plans-v2-used-data-unit-0-0-0","config":{"value":"GB"}},
      {"id":"tabs-plans-v2-available-data-value-0-0-0","config":{"value":474}},
      {"id":"tabs-plans-v2-available-data-unit-0-0-0","config":{"value":"MB"}},
      {"id":"tabs-plans-v2-plan-name-0-1-0","config":{"value":"PROMO INVENTADA"}},
      {"id":"tabs-plans-v2-usage-chart-0-1-0","config":{"data":[{"key":"used","value":0},{"key":"available","value":5120000}]}},
      {"id":"tabs-plans-v2-total-data-value-0-1-0","config":{"value":"5"}},
      {"id":"tabs-plans-v2-total-data-unit-0-1-0","config":{"value":"GB"}},
      {"id":"tabs-plans-v2-available-data-value-0-1-0","config":{"value":"5"}},
      {"id":"tabs-plans-v2-available-data-unit-0-1-0","config":{"value":"GB"}}
    ]}}
    """

    func testSumsPlanAndPromo() throws {
        let e = try HomeFlowParser.parse(Data(Self.fixture.utf8), now: fixedNow, zone: utc)
        XCTAssertEqual(e.totalMB, 15000)
        XCTAssertEqual(e.consumedMB, 9500)
        XCTAssertEqual(e.availableMB, 5474)
        XCTAssertEqual(e.daysLeft, 9)
        XCTAssertEqual(e.cutoffDate, "28 de octubre")
        XCTAssertEqual(e.planName, "Plan Inventado 4")
        XCTAssertEqual(e.buckets.map(\.id), ["0-0-0", "0-1-0"])
        XCTAssertEqual(e.remainingText, "5.47 GB")
        XCTAssertEqual(e.updatedAt, "10:09")
        XCTAssertEqual(e.mbPerGb, 1000)
    }

    func testChartFallbackInKB() throws {
        let json = """
        {"children":[{"id":"tabs-plans-v2-plan-name-0-0-0","config":{"value":"Plan"}},
        {"id":"tabs-plans-v2-usage-chart-0-0-0","config":{"data":[{"key":"used","value":1024000},{"key":"available","value":1024000}]}}]}
        """
        let e = try HomeFlowParser.parse(Data(json.utf8), now: fixedNow, zone: utc)
        XCTAssertEqual(e.totalMB, 2000, accuracy: 0.01)
        XCTAssertEqual(e.consumedMB, 1000, accuracy: 0.01)
        XCTAssertEqual(e.daysLeft, 28) // sin mensaje de corte
    }

    func testDropsSupersededPromo() {
        let b = [
            BucketUsage(id: "0-0-0", name: "Base", consumedMB: 10, totalMB: 10, availableMB: 0),
            BucketUsage(id: "0-1-0", name: "Vieja", consumedMB: 0, totalMB: 5000, availableMB: 0),
            BucketUsage(id: "0-2-0", name: "Nueva", consumedMB: 0, totalMB: 3000, availableMB: 3000),
        ]
        XCTAssertEqual(HomeFlowParser.dropSupersededPromos(b).map(\.id), ["0-0-0", "0-2-0"])
    }

    func testNaturalOrder() {
        XCTAssertEqual(["0-10-0", "0-1-0", "0-0-0"].sorted(by: HomeFlowParser.naturalLess), ["0-0-0", "0-1-0", "0-10-0"])
    }

    func testWebSuffixesAreParsed() throws {
        let json = """
        {"blocks":{"id":"root","children":[
          {"id":"text-plan-name","config":{"value":"Plan Web Inventado"}},
          {"id":"plan-details-row-template-col-2-web-0-0","config":{"value":"28 de octubre"}},
          {"id":"tabs-plans-v2-limited-cutoff-message-web-0-0-0","config":{"segments":[{"text":"Faltan 5 días"}]}},
          {"id":"tabs-plans-v2-plan-name-web-0-0-0","config":{"value":"Datos de mi plan"}},
          {"id":"tabs-plans-v2-total-data-value-web-0-0-0","config":{"value":"8"}},
          {"id":"tabs-plans-v2-total-data-unit-web-0-0-0","config":{"value":"GB"}},
          {"id":"tabs-plans-v2-available-data-value-web-0-0-0","config":{"value":"3"}},
          {"id":"tabs-plans-v2-available-data-unit-web-0-0-0","config":{"value":"GB"}},
          {"id":"tabs-plans-v2-used-data-value-web-0-0-0","config":{"value":"5"}},
          {"id":"tabs-plans-v2-used-data-unit-web-0-0-0","config":{"value":"GB"}}
        ]}}
        """
        let e = try HomeFlowParser.parse(Data(json.utf8), now: fixedNow, zone: utc)
        XCTAssertEqual(e.buckets.map(\.id), ["web-0-0-0"])
        XCTAssertEqual(e.totalMB, 8000)
        XCTAssertEqual(e.availableMB, 3000)
        XCTAssertEqual(e.daysLeft, 5)
        XCTAssertEqual(e.cutoffDate, "28 de octubre")
    }

    func testEmptyThrows() {
        XCTAssertThrowsError(try HomeFlowParser.parse(Data("{}".utf8)))
        XCTAssertThrowsError(try HomeFlowParser.parse(Data("no json".utf8)))
        XCTAssertThrowsError(try HomeFlowParser.parse(Data(#"{"message":"Línea sin plan activo"}"#.utf8))) {
            XCTAssertEqual(($0 as? CarrierError)?.errorDescription, "Línea sin plan activo")
        }
    }
}

final class BaitParserTests: XCTestCase {
    static let fixture = """
    {"success":true,"data":[
      {"category":"Data","type":"BestEffort","unlimited":false,"resume":{"total":10240,"unused":6144,"expire_date":"2026-11-15T23:59:59.000Z"}},
      {"category":"Data","type":"Throttling","unlimited":false,"resume":{"total":10240,"unused":10240,"expire_date":"2026-11-15T23:59:59.000Z"}},
      {"category":"Data","type":"Benefits","offers_detail":[
        {"total":5120,"unused":5120,"expire_date":"2026-11-15T23:59:59.000Z"},
        {"total":9999,"unused":9999,"expire_date":"2026-10-01T23:59:59.000Z"}]},
      {"category":"Data","type":"SocialMedia","unlimited":true,"resume":{"total":5120,"unused":4800,"expire_date":"2026-11-20T23:59:59.000Z"}}
    ]}
    """

    func testSumsBucketsAndSkipsExpiredPromos() throws {
        let e = try BaitParser.parse(Data(Self.fixture.utf8), now: fixedNow, zone: utc)
        XCTAssertEqual(e.totalMB, 25600)
        XCTAssertEqual(e.availableMB, 21504)
        XCTAssertEqual(e.consumedMB, 4096)
        XCTAssertEqual(e.cutoffDate, "15 de noviembre")
        XCTAssertEqual(e.daysLeft, 27)
        XCTAssertEqual(e.mbPerGb, 1024)
        XCTAssertEqual(e.planName, "Mi Bait") // SocialMedia ilimitado no cuenta
        XCTAssertEqual(e.remainingText, "21.00 GB")
    }

    func testLegacyConsumoSchema() throws {
        let json = """
        {"success":true,"proxima_recarga":"15/11/2026","esIlimitado":false,"consumo":[
          {"nombre":"datosVelocidadNormal","mb_totales":10240,"mb_usados":2048,"mb_disponibles":8192},
          {"nombre":"datosVelocidadReducida","mb_totales":5120,"mb_usados":0,"mb_disponibles":5120},
          {"nombre":"minutos","min_disponibles":100}
        ]}
        """
        let e = try BaitParser.parse(Data(json.utf8), now: fixedNow, zone: utc)
        XCTAssertEqual(e.totalMB, 15360)
        XCTAssertEqual(e.availableMB, 13312)
        XCTAssertEqual(e.consumedMB, 2048)
        XCTAssertEqual(e.cutoffDate, "15 de noviembre")
        XCTAssertEqual(e.daysLeft, 27)
    }

    func testFailureMessage() {
        XCTAssertThrowsError(try BaitParser.parse(Data(#"{"success":false,"message":"Número inválido"}"#.utf8))) {
            XCTAssertEqual(($0 as? CarrierError)?.errorDescription, "Número inválido")
        }
    }
}

final class MovistarTests: XCTestCase {
    static let plain = """
    {"offering":"Plan Inventado","bolton":[
      {"name":"Navegación","vigencia":"28/10/2026","consumption":65,"consumptionLabel":"Llevas 6.50 GB de 10.00 GB","totalBenefit":"10.00 GB"},
      {"name":"Redes Sociales","vigencia":"28/10/2026","consumption":0,"consumptionLabel":"Ilimitado","totalBenefit":"Ilimitado"},
      {"name":"Minutos","totalBenefit":"Ilimitado"}],
     "saldos":{"topupsBalanceExpiration":"30/10/2026"}}
    """

    func testParser() throws {
        let e = try MovistarParser.parse(Data(Self.plain.utf8), now: fixedNow, zone: utc)
        XCTAssertEqual(e.totalMB, 10240)
        XCTAssertEqual(e.consumedMB, 6656)
        XCTAssertEqual(e.availableMB, 3584)
        XCTAssertEqual(e.cutoffDate, "28 de octubre")
        XCTAssertEqual(e.daysLeft, 9)
        XCTAssertEqual(e.planName, "Plan Inventado")
        XCTAssertFalse(e.unlimited)
    }

    func testUnlimitedOnly() throws {
        let json = #"{"bolton":[{"name":"Navegación","consumptionLabel":"Ilimitado","totalBenefit":"Ilimitado","vigencia":"2026-10-28"}]}"#
        let e = try MovistarParser.parse(Data(json.utf8), now: fixedNow, zone: utc)
        XCTAssertTrue(e.unlimited)
        XCTAssertEqual(e.planName, "Movistar Ilimitado")
    }

    func testPercentFallbackAndEpochDate() throws {
        let json = #"{"bolton":[{"name":"Internet","consumption":25,"totalBenefit":"4 GB","vigencia":1793145600000}]}"#
        let e = try MovistarParser.parse(Data(json.utf8), now: fixedNow, zone: utc)
        XCTAssertEqual(e.totalMB, 4096)
        XCTAssertEqual(e.consumedMB, 1024)
    }

    func testCryptoRoundTripWithFixedIV() throws {
        let key = MovistarClient.fallbackGuardKey
        let enc = try MovistarCrypto.encrypt(Self.plain, guardKey: key, iv: Data(repeating: 7, count: 12))
        XCTAssertFalse(enc.contains("+") || enc.contains("/") || enc.contains("="))
        let parts = enc.split(separator: ":").map(String.init)
        XCTAssertEqual(try MovistarCrypto.decrypt(parts[0], iv: parts[1], guardKey: key), Self.plain)
        XCTAssertThrowsError(try MovistarCrypto.decrypt(parts[0], iv: parts[1], guardKey: String(repeating: "x", count: 32)))
    }

    func testGuardStringExtraction() {
        let html = #"<script>const guardString = "MDM4MTg5NTQwNzIyNjEyNjc5MzM5MjE0NTMwMjgwNjg=";</script>"#
        XCTAssertEqual(MovistarClient.extractGuardKey(html), "03818954072261267933921453028068")
        XCTAssertNil(MovistarClient.decodeGuardString("YWJj"))
    }
}

final class ATTTests: XCTestCase {
    func testCryptoJSMatchesOpenSSL() throws {
        // Generado con: openssl enc -aes-256-cbc -md md5 -S 0102030405060708 -pass pass:clave-de-prueba
        let salt = Data([1, 2, 3, 4, 5, 6, 7, 8])
        let body = Data(base64Encoded: "CXDF9hToi+dT1Y9ZMelRFmQfSXeL1oZouUH64sGdZPE=")!
        let openssl = (Data("Salted__".utf8) + salt + body).base64EncodedString()
        XCTAssertEqual(try CryptoJSAES.encrypt(#"{"hola":"mundo"}"#, passphrase: "clave-de-prueba", salt: salt), openssl)
        XCTAssertEqual(try CryptoJSAES.decrypt(openssl, passphrase: "clave-de-prueba"), #"{"hola":"mundo"}"#)
    }

    func testRoundTripRandomSalt() throws {
        let enc = try CryptoJSAES.encrypt("contraseña-inventada", passphrase: ATTClient.passwordKey)
        XCTAssertTrue(enc.hasPrefix("U2FsdGVkX1")) // "Salted__" en Base64, igual que CryptoJS
        XCTAssertEqual(try CryptoJSAES.decrypt(enc, passphrase: ATTClient.passwordKey), "contraseña-inventada")
    }

    func testSessionKeyFromHTML() {
        XCTAssertEqual(ATTClient.sessionKey(fromHTML: #"<head><meta name="__kf" content="334dcbed"><meta name="__sk" content="aaaabbbbccccddddeeeeffff"></head>"#),
                       "aaaabbbbccccddddeeeeffff")
        XCTAssertEqual(ATTClient.sessionKey(fromHTML: #"<meta name="__kf" content="334dcbed">"#), ATTClient.fallbackApiKey)
        XCTAssertNil(ATTClient.sessionKey(fromHTML: "<html></html>"))
    }

    func testEncryptedResponseDecoding() throws {
        let key = "aaaabbbbccccddddeeeeffff"
        let inner = try CryptoJSAES.encrypt(#"{"token":"jwt-inventado"}"#, passphrase: key)
        let body = JSON.data(["encrypted_data": inner])
        XCTAssertEqual(ATTClient.decodeResponse(body, key: key)?.str("token"), "jwt-inventado")
    }

    func testPostpaidSchema() throws {
        let json: [String: Any] = JSON.object("""
        {"userBalances":[{"ServicePlan":{"ProductRatePlanName":"Plan Inventado 11 GB","ProductRatePlanID":"111","remainCutOffDays":"9",
          "allowances":[
            {"AllowanceID":"111","AllowanceDescription":"Datos del plan","FriendlyName":"Datos del plan","UnitType":"KBytes",
             "Quota":"11534336","RemainingQuota":"6291456","UtilizedQuota":"5242880","Unlimited":"N","EndTime":"2026-10-28T23:59:59"},
            {"AllowanceID":"222","AllowanceDescription":"Datos Promocionales","FriendlyName":"Bono","UnitType":"MBytes",
             "Quota":"3072","RemainingQuota":"3072","UtilizedQuota":"0","Unlimited":"N","EndTime":"2026-11-05T23:59:59"},
            {"AllowanceID":"333","AllowanceDescription":"Redes sociales","UnitType":"MBytes","Quota":"5000","RemainingQuota":"5000","Unlimited":"N","EndTime":"2026-10-28T23:59:59"},
            {"AllowanceID":"444","AllowanceDescription":"Vencido","UnitType":"MBytes","Quota":"999","RemainingQuota":"999","Unlimited":"N","EndTime":"2026-10-01T23:59:59"},
            {"AllowanceID":"555","AllowanceDescription":"Minutos","UnitType":"Minutes","Quota":"1000","RemainingQuota":"1000","Unlimited":"N"}
          ]}}]}
        """)!
        let e = try ATTParser.parse(json, now: fixedNow, zone: utc)
        XCTAssertEqual(e.totalMB, 11264 + 3072)
        XCTAssertEqual(e.availableMB, 6144 + 3072)
        XCTAssertEqual(e.consumedMB, 5120)
        XCTAssertEqual(e.daysLeft, 9)
        XCTAssertEqual(e.cutoffDate, "28 de octubre")
        XCTAssertEqual(e.planName, "Plan Inventado 11 GB")
        XCTAssertEqual(e.mbPerGb, 1024)
        XCTAssertEqual(e.remainingText, "9.00 GB")
    }

    func testPrepaidSchemaSingleObject() throws {
        let json: [String: Any] = JSON.object("""
        {"userBalances":{"MTX_SS_GetBalanceOutVO":{"BalanceVO":{"AllowanceVO":
          {"FriendlyName":"Internet","AllowanceOfferType":"base","UnitType":"MBytes","Quota":"2048","RemainingQuota":"1024","UtilizedQuota":"1024","Unlimited":"N","EndTime":"2026-10-25T23:59:59"}
        }}}}
        """)!
        let e = try ATTParser.parse(json, planName: "AT&T Go Inventado", now: fixedNow, zone: utc)
        XCTAssertEqual(e.totalMB, 2048)
        XCTAssertEqual(e.daysLeft, 6)
        XCTAssertEqual(e.cutoffDate, "25 de octubre")
        XCTAssertEqual(e.planName, "AT&T Go Inventado")
    }

    func testDoubleEncodedEncryptedResponseDecoding() throws {
        let key = "3a3349dae2b56a533a32c604"
        // El BFF real de AT&T cifra un JSON doblemente serializado (JSON.stringify sobre un string JSON).
        let doubleEncoded = JSON.string(#"{"token":"jwt-real","userInfo":{"subscriber_type":99}}"#)
        let enc = try CryptoJSAES.encrypt(doubleEncoded, passphrase: key)
        let body = JSON.data(["encrypted_data": enc])
        let decoded = ATTClient.decodeResponse(body, key: key)
        XCTAssertEqual(decoded?.str("token"), "jwt-real")
        XCTAssertEqual(decoded?.obj("userInfo")?.num("subscriber_type"), 99)
    }

    func testAmdocsPrepaidAndFenixSchemas() throws {
        let amdocs = JSON.object("""
        {"userBalances":[{"ServicePlan":{"ProductRatePlanName":"AT&T Más","prepaidBalanceAmount":"150.00",
          "allowances":[
            {"AllowanceID":"20001","FriendlyName":"AT&T Más","AllowanceDescription":"Paquete","UnitType":"ocurrencia","Quota":"1","RemainingQuota":"1","Unlimited":"N","EndTime":"2026-10-29T23:59:59"},
            {"AllowanceID":"20002","FriendlyName":"Datos Incluidos","AllowanceDescription":"Internet libre","UnitType":"MBytes","Quota":"3072","RemainingQuota":"2048","UtilizedQuota":"1024","Unlimited":0,"EndTime":"2026-10-29T23:59:59"},
            {"AllowanceID":"20006","FriendlyName":"Minutos","AllowanceDescription":"Minutos","UnitType":"minutos","Quota":"1","RemainingQuota":"1","Unlimited":1,"EndTime":"2026-10-29T23:59:59"}
          ]}}]}
        """)!
        let e1 = try ATTParser.parse(amdocs, now: fixedNow, zone: utc)
        XCTAssertEqual(e1.totalMB, 3072)
        XCTAssertEqual(e1.availableMB, 2048)
        XCTAssertEqual(e1.daysLeft, 10)
        XCTAssertEqual(e1.cutoffDate, "29 de octubre")

        let fenix = JSON.object("""
        {"fenixBalances":{"responseSubscriber":{"freeUnits":[
          {"name":"Free Units","freeUnit":{"totalAmt":5120,"unusedAmt":3072}},
          {"name":"Free Units 2","freeUnit":{"totalAmt":1024,"unusedAmt":1024}},
          {"name":"Voice","freeUnit":{"totalAmt":500,"unusedAmt":500}}
        ]}}}
        """)!
        let e2 = try ATTParser.parse(fenix, now: fixedNow, zone: utc)
        XCTAssertEqual(e2.totalMB, 6144)
        XCTAssertEqual(e2.availableMB, 4096)
        XCTAssertEqual(e2.consumedMB, 2048)
    }

    func testLongUnitNamesAddOnWithoutQuotaAndComparteloShare() throws {
        // AT&T devuelve "megabytes", "kilobytes", "gigabytes" y "bytes" en producción (`dataToGB` de att_main.js),
        // y en paquetes adicionales `Quota` puede venir en 0 o ausente.
        let json = JSON.object("""
        {"userBalances":[{"ServicePlan":{"ProductRatePlanName":"AT&T Compártelo","remainCutOffDays":"12",
          "allowances":[
            {"AllowanceID":"10","FriendlyName":"Bono Megas","AllowanceDescription":"Internet libre","UnitType":"megabytes","Quota":"0","RemainingQuota":"512","UtilizedQuota":"512","Unlimited":"N","EndTime":"2026-10-31 00:00:00"},
            {"AllowanceID":"11","FriendlyName":"Bono Bytes","AllowanceDescription":"Datos con redes","UnitType":"bytes","Quota":"1073741824","RemainingQuota":"536870912","UtilizedQuota":"536870912","Unlimited":"N","EndTime":"2026-10-31T23:59:59"},
            {"AllowanceID":"12","FriendlyName":"Bono GB","AllowanceDescription":"Datos","UnitType":"gigabytes","Quota":"2","RemainingQuota":"1.5","UtilizedQuota":"0.5","Unlimited":"N","EndTime":"2026-10-31T23:59:59"},
            {"AllowanceID":"13","FriendlyName":"Bono KB","AllowanceDescription":"Datos","UnitType":"kilobytes","Quota":"1048576","RemainingQuota":"524288","UtilizedQuota":"524288","Unlimited":"N","EndTime":"2026-10-31T23:59:59"}
          ]}}]}
        """)!
        let shareJson = JSON.object("""
        {"data":[{"Container":[{"name":"Internet","inclMgBucket":"10.00","disMgBucket":"7.50"}]}]}
        """)!
        let shareBucket = try XCTUnwrap(ATTParser.parseShareBucket(shareJson))
        XCTAssertEqual(shareBucket.totalMB, 10240)
        XCTAssertEqual(shareBucket.availableMB, 7680)

        let e = try ATTParser.parse(json, sharedBucket: shareBucket, now: fixedNow, zone: utc)
        // 10240 (share) + 1024 (megabytes sin Quota) + 1024 (bytes) + 2048 (gigabytes) + 1024 (kilobytes) = 15360 MB
        XCTAssertEqual(e.totalMB, 15360, accuracy: 0.01)
        // 7680 + 512 + 512 + 1536 + 512 = 10752 MB
        XCTAssertEqual(e.availableMB, 10752, accuracy: 0.01)
        XCTAssertEqual(e.daysLeft, 12)
    }

    func testNoAllowancesThrows() {
        XCTAssertThrowsError(try ATTParser.parse(["userBalances": [String: Any]()]))
    }
}
