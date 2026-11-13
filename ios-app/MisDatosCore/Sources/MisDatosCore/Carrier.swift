import Foundation

/// Qué necesita cada compañía para consultar el consumo.
public enum CredentialKind: String, Codable, Sendable {
    /// Número + contraseña (Telcel, AT&T).
    case password
    /// Solo el número (Bait).
    case none
    /// Iniciar sesión en su portal dentro de la app; se guarda el token de sesión (Movistar, por reCAPTCHA).
    case webSession
}

/// Compañías soportadas. Agregar una nueva = un caso aquí + una clase que implemente
/// `UsageProvider` y su rama en `Carrier.makeProvider`. El widget y las pantallas no cambian.
public enum Carrier: String, Codable, CaseIterable, Identifiable, Sendable {
    case telcel = "TELCEL"
    case bait = "BAIT"
    case movistar = "MOVISTAR"
    case att = "ATT"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .telcel: "Telcel"
        case .bait: "Bait"
        case .movistar: "Movistar"
        case .att: "AT&T"
        }
    }

    public var credential: CredentialKind {
        switch self {
        case .telcel, .att: .password
        case .bait: .none
        case .movistar: .webSession
        }
    }

    /// Si hay un secreto (contraseña o token) que guardar en el Keychain.
    public var needsSecret: Bool { credential != .none }

    /// Un `switch` exhaustivo: si se agrega una compañía y se olvida aquí, NO compila.
    public func makeProvider(keys: KeyCache) -> UsageProvider {
        switch self {
        case .telcel: TelcelClient(keys: keys)
        case .bait: BaitClient(keys: keys)
        case .movistar: MovistarClient(keys: keys)
        case .att: ATTClient()
        }
    }
}

/// Consulta el consumo de una línea. Cada compañía tiene su propia implementación (patrón Strategy).
public protocol UsageProvider: Sendable {
    /// - Parameter password: contraseña o token de sesión; nil o vacío si la compañía no lo necesita.
    func fetchUsage(phone: String, password: String?) async throws -> UsageEntry
}

/// Errores de las compañías. Solo `.network` se reintenta: repetir un login fallido puede bloquear la cuenta.
public enum CarrierError: LocalizedError, Equatable, Sendable {
    /// Sin señal, tiempo agotado, DNS… Se reintenta.
    case network(String)
    /// La compañía dijo que el número o la contraseña no son válidos. NUNCA se reintenta.
    case invalidCredentials(String)
    /// La compañía rechazó el inicio de sesión sin culpar la contraseña (antibots, 5xx). No se reintenta.
    case loginBlocked(String)
    /// La sesión web (Movistar) caducó: hay que volver a iniciar sesión en la app. No se reintenta.
    case sessionExpired(String)
    /// Respuesta inesperada de la compañía.
    case carrier(String)

    public var errorDescription: String? {
        switch self {
        case let .network(m), let .invalidCredentials(m), let .loginBlocked(m), let .sessionExpired(m), let .carrier(m): m
        }
    }

    public var isRetryable: Bool {
        if case .network = self { return true }
        return false
    }

    /// Razón corta para el pie del widget (ahí no cabe el mensaje completo).
    public var shortReason: String {
        switch self {
        case .network: "Sin conexión"
        case .invalidCredentials: "Revisa la contraseña"
        case .loginBlocked: "La compañía bloqueó el acceso"
        case .sessionExpired: "Inicia sesión de nuevo"
        case .carrier: "Error de la compañía"
        }
    }

    /// Convierte cualquier error (URLError, etc.) en un `CarrierError`.
    public static func from(_ error: Error) -> CarrierError {
        if let e = error as? CarrierError { return e }
        if error is URLError { return .network("Sin conexión") }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return .network("Sin conexión") }
        return .carrier(error.localizedDescription)
    }
}

/// Guarda llaves PÚBLICAS que las compañías publican en el JavaScript de su sitio y a veces rotan
/// (Telcel: Basic; Bait: x-ord-service; Movistar: guardString). No son secretos del usuario.
public protocol KeyCache: AnyObject, Sendable {
    func get(_ name: String) -> String?
    func put(_ name: String, _ value: String)
}

public final class InMemoryKeyCache: KeyCache, @unchecked Sendable {
    private var values: [String: String] = [:]
    private let lock = NSLock()
    public init() {}
    public func get(_ name: String) -> String? { lock.withLock { values[name] } }
    public func put(_ name: String, _ value: String) { lock.withLock { values[name] = value } }
}

public final class UserDefaultsKeyCache: KeyCache, @unchecked Sendable {
    private let defaults: UserDefaults
    public init(defaults: UserDefaults) { self.defaults = defaults }
    public func get(_ name: String) -> String? { defaults.string(forKey: "key_\(name)") }
    public func put(_ name: String, _ value: String) { defaults.set(value, forKey: "key_\(name)") }
}

public enum Phone {
    /// "+52 (55) 1234-5678" -> "5512345678"
    public static func normalize(_ raw: String) -> String {
        String(raw.filter(\.isASCIIDigitChar).suffix(10))
    }
}

extension Character {
    var isASCIIDigitChar: Bool { isASCII && isNumber }
}
