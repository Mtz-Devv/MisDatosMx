import Foundation

/// Respuesta HTTP simplificada.
public struct HTTPResponse: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data
    public var text: String { String(decoding: body, as: UTF8.self) }

    public func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// Cliente HTTP inyectable (las pruebas usan uno falso).
public protocol HTTPClient: Sendable {
    func send(_ request: URLRequest, followRedirects: Bool) async throws -> HTTPResponse
}

public extension HTTPClient {
    func send(_ request: URLRequest) async throws -> HTTPResponse { try await send(request, followRedirects: true) }
}

/// URLSession "ephemeral": cookies solo en memoria y por consulta (como la sesión de OkHttp).
/// Los errores de red (URLError) se convierten en `CarrierError.network`.
public final class URLSessionHTTPClient: HTTPClient, @unchecked Sendable {
    private let session: URLSession

    public init(timeout: TimeInterval = 30) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 2
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        config.urlCache = nil
        session = URLSession(configuration: config)
    }

    public func send(_ request: URLRequest, followRedirects: Bool) async throws -> HTTPResponse {
        do {
            let delegate = followRedirects ? nil : NoRedirectDelegate()
            let (data, response) = try await session.data(for: request, delegate: delegate)
            guard let http = response as? HTTPURLResponse else { throw CarrierError.network("Respuesta no HTTP") }
            var headers: [String: String] = [:]
            for (k, v) in http.allHeaderFields { headers["\(k)"] = "\(v)" }
            return HTTPResponse(status: http.statusCode, headers: headers, body: data)
        } catch let e as URLError {
            throw CarrierError.network("Sin conexión (\(e.code.rawValue))")
        }
    }

    public func invalidate() { session.invalidateAndCancel() }
}

/// Para leer el `Location` de un 302 sin seguirlo (login OIDC de Telcel).
private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum Form {
    /// Igual que java.net.URLEncoder: solo letras, números y ".-*_" van tal cual; el espacio es "+".
    static func encode(_ value: String) -> String {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        allowed.insert(charactersIn: ".-*_ ")
        let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
        return encoded.replacingOccurrences(of: " ", with: "+")
    }
}

enum JSON {
    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? [String: Any]
    }

    static func object(_ text: String) -> [String: Any]? { object(Data(text.utf8)) }

    static func data(_ value: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data()
    }

    static func string(_ value: Any) -> String { String(decoding: data(value), as: UTF8.self) }
}

extension Dictionary where Key == String, Value == Any {
    func str(_ key: String) -> String? { self[key] as? String }
    func obj(_ key: String) -> [String: Any]? { self[key] as? [String: Any] }
    func arr(_ key: String) -> [Any]? { self[key] as? [Any] }

    /// Acepta números (5) o textos numéricos ("5").
    func num(_ key: String) -> Double? { Self.number(self[key]) }

    func bool(_ key: String) -> Bool? {
        if let n = self[key] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
        return nil
    }

    static func number(_ any: Any?) -> Double? {
        if let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.doubleValue }
        if let s = any as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }
}

extension String {
    func firstMatch(_ pattern: String, group: Int = 1, options: NSRegularExpression.Options = []) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: options),
              let m = re.firstMatch(in: self, range: NSRange(startIndex..., in: self)),
              m.numberOfRanges > group, let r = Range(m.range(at: group), in: self) else { return nil }
        return String(self[r])
    }
}
