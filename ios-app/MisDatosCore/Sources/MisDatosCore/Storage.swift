import Foundation
import Security

/// Dónde vive lo compartido entre la app y el widget (App Group).
public enum AppGroup {
    /// Se lee del Info.plist (`AppGroupID`) para cambiarlo en un solo lugar (project.yml).
    public static let id: String = Bundle.main.object(forInfoDictionaryKey: "AppGroupID") as? String ?? "group.mx.misdatos.ios"

    public static var defaults: UserDefaults { UserDefaults(suiteName: id) ?? .standard }

    public static var containerURL: URL {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }
}

/// Secretos (contraseñas y tokens de sesión) en el Keychain, compartidos con el widget vía el App Group.
/// Nunca en UserDefaults ni en logs.
public protocol SecretStore: Sendable {
    func read(_ account: String) -> String?
    func write(_ account: String, _ value: String) throws
    func delete(_ account: String)
}

public struct KeychainSecretStore: SecretStore {
    let service = "mx.misdatos.secrets"
    let accessGroup: String?

    public init(accessGroup: String? = AppGroup.id) { self.accessGroup = accessGroup }

    private func base(_ account: String) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let accessGroup { q[kSecAttrAccessGroup as String] = accessGroup }
        return q
    }

    public func read(_ account: String) -> String? {
        var q = base(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func write(_ account: String, _ value: String) throws {
        delete(account)
        var q = base(account)
        q[kSecValueData as String] = Data(value.utf8)
        // Disponible tras el primer desbloqueo: el refresco en segundo plano y el widget lo necesitan.
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw CarrierError.carrier("No se pudo guardar en el Keychain (\(status))") }
    }

    public func delete(_ account: String) { SecItemDelete(base(account) as CFDictionary) }
}

public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private var values: [String: String] = [:]
    private let lock = NSLock()
    public init() {}
    public func read(_ account: String) -> String? { lock.withLock { values[account] } }
    public func write(_ account: String, _ value: String) throws { lock.withLock { values[account] = value } }
    public func delete(_ account: String) { lock.withLock { values[account] = nil } }
}

/// Una línea guardada. La contraseña NO está aquí: vive en el Keychain.
public struct Account: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var alias: String
    public var phone: String
    public var carrier: Carrier

    public init(id: String = UUID().uuidString, alias: String, phone: String, carrier: Carrier) {
        self.id = id
        self.alias = alias
        self.phone = phone
        self.carrier = carrier
    }
}

/// Lista de líneas (en el App Group) + secretos (en el Keychain).
public final class AccountStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let secrets: SecretStore
    private let lock = NSLock()
    private static let key = "accounts"

    public init(defaults: UserDefaults = AppGroup.defaults, secrets: SecretStore = KeychainSecretStore()) {
        self.defaults = defaults
        self.secrets = secrets
    }

    public func list() -> [Account] {
        guard let data = defaults.data(forKey: Self.key) else { return [] }
        return (try? JSONDecoder().decode([Account].self, from: data)) ?? []
    }

    public func get(_ id: String) -> Account? { list().first { $0.id == id } }

    /// nil si falta el secreto; "" si la compañía no lo usa.
    public func secret(_ id: String) -> String? {
        guard let account = get(id) else { return nil }
        if !account.carrier.needsSecret { return "" }
        return secrets.read(id)
    }

    /// Crea o edita. Al editar, un secreto vacío conserva el anterior si es la misma compañía.
    @discardableResult
    public func save(_ account: Account, secret: String?) throws -> Account {
        try lock.withLock {
            var all = list()
            let previous = all.first { $0.id == account.id }
            if account.carrier != .movistar {
                secrets.delete("webpass_\(account.id)") // si cambió de Movistar a otra compañía, limpiamos su contraseña web
            }
            if !account.carrier.needsSecret {
                secrets.delete(account.id) // no guardamos nada que no se necesita
            } else if let secret, !secret.isEmpty {
                try secrets.write(account.id, secret)
            } else if previous?.carrier != account.carrier || secrets.read(account.id) == nil {
                throw CarrierError.carrier(account.carrier == .movistar
                    ? "Inicia sesión en Movistar para guardar la línea"
                    : "La contraseña es obligatoria para \(account.carrier.displayName)")
            }
            if let i = all.firstIndex(where: { $0.id == account.id }) { all[i] = account } else { all.append(account) }
            defaults.set(try JSONEncoder().encode(all), forKey: Self.key)
            return account
        }
    }

    public func updateSecret(_ id: String, _ value: String) throws { try secrets.write(id, value) }

    /// Contraseña opcional de Mi Movistar (en el Keychain, separada del token `p_id`) para renovar la sesión en el WebView sin volver a escribirla.
    public func webPassword(_ id: String) -> String? { secrets.read("webpass_\(id)") }

    public func saveWebPassword(_ id: String, _ value: String?) throws {
        guard let value, !value.isEmpty else { return }
        try secrets.write("webpass_\(id)", value)
    }

    public func deleteWebPassword(_ id: String) {
        secrets.delete("webpass_\(id)")
    }

    public func delete(_ id: String) {
        lock.withLock {
            secrets.delete(id)
            secrets.delete("webpass_\(id)")
            let all = list().filter { $0.id != id }
            defaults.set(try? JSONEncoder().encode(all), forKey: Self.key)
        }
    }
}

/// Último consumo de cada línea + razón del último fallo (para el pie del widget).
public final class UsageCache: @unchecked Sendable {
    private let defaults: UserDefaults
    public init(defaults: UserDefaults = AppGroup.defaults) { self.defaults = defaults }

    public func load(_ id: String) -> UsageEntry? {
        guard let data = defaults.data(forKey: "entry_\(id)"),
              var e = try? JSONDecoder().decode(UsageEntry.self, from: data) else { return nil }
        e.isCached = true
        return e
    }

    /// El dato guardado solo si es más nuevo que `maxAge`.
    public func loadFresh(_ id: String, maxAge: TimeInterval, now: Date = Date()) -> UsageEntry? {
        guard maxAge > 0, let e = load(id) else { return nil }
        return Double(DateUtil.millis(now) - e.timestampMillis) / 1000 < maxAge ? e : nil
    }

    public func save(_ id: String, _ entry: UsageEntry) {
        defaults.set(try? JSONEncoder().encode(entry), forKey: "entry_\(id)")
    }

    public func saveError(_ id: String, _ reason: String) { defaults.set(reason, forKey: "error_\(id)") }
    public func clearError(_ id: String) { defaults.removeObject(forKey: "error_\(id)") }
    public func lastError(_ id: String) -> String? { defaults.string(forKey: "error_\(id)") }

    public func delete(_ id: String) {
        defaults.removeObject(forKey: "entry_\(id)")
        clearError(id)
    }
}

/// Historial (máx. una foto por hora, últimos 45 días): gráfica y ritmo real del pronóstico.
public final class UsageHistoryStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let lock = NSLock()
    static let keepDays = 45.0

    public init(defaults: UserDefaults = AppGroup.defaults) { self.defaults = defaults }

    public func samples(_ id: String) -> [UsageSample] {
        guard let data = defaults.data(forKey: "samples_\(id)") else { return [] }
        return (try? JSONDecoder().decode([UsageSample].self, from: data)) ?? []
    }

    public func record(_ id: String, _ entry: UsageEntry) {
        guard entry.totalMB > 0 else { return }
        lock.withLock {
            let cutoff = entry.timestampMillis - Int64(Self.keepDays * 86_400_000)
            var kept = samples(id).filter { $0.timestampMillis >= cutoff }
            // Una foto por hora basta: si la última es de hace menos de 1 h, se reemplaza.
            if let last = kept.last, entry.timestampMillis - last.timestampMillis < 3_600_000 { kept.removeLast() }
            kept.append(UsageSample(timestampMillis: entry.timestampMillis, consumedMB: entry.consumedMB))
            defaults.set(try? JSONEncoder().encode(kept), forKey: "samples_\(id)")
        }
    }

    public func delete(_ id: String) { defaults.removeObject(forKey: "samples_\(id)") }
}
