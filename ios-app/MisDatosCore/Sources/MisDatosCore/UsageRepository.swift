import Foundation

/// Resultado de un refresco.
/// - `retryable`: true solo si falló la RED; un error de contraseña o de la compañía NO se reintenta.
public struct RefreshResult: Sendable {
    public var entry: UsageEntry
    public var error: String?
    public var retryable: Bool
    public init(entry: UsageEntry, error: String? = nil, retryable: Bool = false) {
        self.entry = entry
        self.error = error
        self.retryable = retryable
    }
}

/// Único punto que decide de dónde salen los datos: caché reciente, la compañía o respaldo.
/// La app, el widget y el refresco en segundo plano pasan por aquí; ninguno habla directo con la red.
public final class UsageRepository: @unchecked Sendable {
    public let accounts: AccountStore
    public let cache: UsageCache
    public let history: UsageHistoryStore
    private let providers: @Sendable (Carrier) -> UsageProvider
    private let processLock: ProcessLock?
    /// Pausa antes del único reintento por falla de red.
    private let networkRetryDelay: TimeInterval

    public static let shared = UsageRepository()

    public init(
        accounts: AccountStore = AccountStore(), cache: UsageCache = UsageCache(), history: UsageHistoryStore = UsageHistoryStore(),
        providers: (@Sendable (Carrier) -> UsageProvider)? = nil,
        processLock: ProcessLock? = ProcessLock(url: AppGroup.containerURL.appendingPathComponent("refresh.lock")),
        networkRetryDelay: TimeInterval = 4
    ) {
        self.accounts = accounts
        self.cache = cache
        self.history = history
        let keys = UserDefaultsKeyCache(defaults: AppGroup.defaults)
        self.providers = providers ?? { $0.makeProvider(keys: keys) }
        self.processLock = processLock
        self.networkRetryDelay = networkRetryDelay
    }

    public func cachedOrFallback(_ id: String?) -> UsageEntry {
        id.flatMap { cache.load($0) } ?? .errorFallback
    }

    public func deleteAccount(_ id: String) {
        accounts.delete(id)
        cache.delete(id)
        history.delete(id)
    }

    /// Consulta una línea. Las consultas van UNA POR UNA (en este proceso con `AsyncLock` y entre la app
    /// y el widget con un candado de archivo): Telcel bloquea sesiones simultáneas.
    /// - Parameter minAge: si el dato guardado es más nuevo que esto, no se consulta a la compañía.
    public func refresh(_ id: String, minAge: TimeInterval) async -> RefreshResult {
        await AsyncLock.refresh.lock()
        defer { Task { await AsyncLock.refresh.unlock() } }

        if let fresh = cache.loadFresh(id, maxAge: minAge) { return RefreshResult(entry: fresh) }
        guard let account = accounts.get(id) else { return RefreshResult(entry: .errorFallback, error: "La línea ya no existe") }
        guard let secret = accounts.secret(id) else {
            let reason = account.carrier == .movistar ? "Inicia sesión de nuevo" : "Revisa la contraseña"
            cache.saveError(id, reason)
            return RefreshResult(entry: cachedOrFallback(id), error: account.carrier == .movistar
                ? "Inicia sesión en Movistar de nuevo para \(account.alias)"
                : "Vuelve a escribir la contraseña de \(account.alias)")
        }

        // Otro proceso (app o widget) puede estar consultando: se espera hasta 45 s.
        guard let processLock, await processLock.acquire(timeout: 45) else {
            if processLock == nil { return await fetch(account, secret) }
            return RefreshResult(entry: cachedOrFallback(id), error: "Otra consulta en curso", retryable: true)
        }
        defer { processLock.release() }
        // Mientras esperábamos, el otro proceso pudo haber actualizado esta misma línea.
        if let fresh = cache.loadFresh(id, maxAge: minAge) { return RefreshResult(entry: fresh) }
        return await fetch(account, secret)
    }

    private func fetch(_ account: Account, _ secret: String) async -> RefreshResult {
        let provider = providers(account.carrier)
        var attempt = 0
        while true {
            do {
                let entry = try await provider.fetchUsage(phone: account.phone, password: secret)
                cache.save(account.id, entry)
                cache.clearError(account.id)
                history.record(account.id, entry)
                return RefreshResult(entry: entry)
            } catch {
                let e = CarrierError.from(error)
                // Solo la red se reintenta (una vez). Credenciales y sesión, NUNCA.
                if e.isRetryable && attempt == 0 && networkRetryDelay >= 0 {
                    attempt += 1
                    try? await Task.sleep(nanoseconds: UInt64(networkRetryDelay * 1_000_000_000))
                    continue
                }
                cache.saveError(account.id, e.shortReason)
                return RefreshResult(entry: cachedOrFallback(account.id), error: e.errorDescription ?? e.shortReason,
                                     retryable: e.isRetryable)
            }
        }
    }

    /// Refresca todas las líneas una por una.
    @discardableResult
    public func refreshAll(minAge: TimeInterval) async -> [String: RefreshResult] {
        var out: [String: RefreshResult] = [:]
        for account in accounts.list() { out[account.id] = await refresh(account.id, minAge: minAge) }
        return out
    }
}

/// Candado asíncrono FIFO (un `actor` solo no basta: con `await` adentro se intercalan las llamadas).
public actor AsyncLock {
    public static let refresh = AsyncLock()
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public func lock() async {
        if !locked { locked = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    public func unlock() {
        if waiters.isEmpty { locked = false } else { waiters.removeFirst().resume() }
    }
}

/// Candado entre procesos (app y extensión del widget) con `flock` sobre un archivo del App Group.
public final class ProcessLock: @unchecked Sendable {
    private let url: URL
    private var fd: Int32 = -1

    public init(url: URL) { self.url = url }

    public func acquire(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        let handle = open(url.path, O_CREAT | O_RDWR, 0o644)
        guard handle >= 0 else { return true } // sin archivo no podemos coordinar; se sigue (el lock en memoria sigue activo)
        while true {
            if flock(handle, LOCK_EX | LOCK_NB) == 0 { fd = handle; return true }
            if Date() > deadline { close(handle); return false }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    public func release() {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }
}
