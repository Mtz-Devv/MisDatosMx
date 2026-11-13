import AppIntents
import MisDatosCore
import WidgetKit

enum WidgetKinds {
    static let usage = "MisDatosWidget"
}

/// Diseño del widget.
enum LayoutStyle: String, AppEnum {
    case gauge, bar
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Diseño"
    static let caseDisplayRepresentations: [LayoutStyle: DisplayRepresentation] = [
        .gauge: "Medidor", .bar: "Barra",
    ]
}

/// Color del texto del widget.
enum TextTone: String, AppEnum {
    case auto, white, black
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Color del texto"
    static let caseDisplayRepresentations: [TextTone: DisplayRepresentation] = [
        .auto: "Automático", .white: "Blanco", .black: "Negro",
    ]
}

/// Una línea guardada, elegible en la configuración del widget.
struct AccountEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Línea"
    static let defaultQuery = AccountQuery()
    var id: String
    var alias: String
    var detail: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(alias)", subtitle: "\(detail)") }

    init(_ a: Account) {
        id = a.id
        alias = a.alias
        detail = "\(a.carrier.displayName) · \(a.phone.suffix(4))"
    }
}

struct AccountQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [AccountEntity] {
        AccountStore().list().filter { identifiers.contains($0.id) }.map(AccountEntity.init)
    }

    func suggestedEntities() async throws -> [AccountEntity] { AccountStore().list().map(AccountEntity.init) }
    func defaultResult() async -> AccountEntity? { AccountStore().list().first.map(AccountEntity.init) }
}

/// Una imagen de fondo guardada desde la app.
struct BackgroundEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Imagen de fondo"
    static let defaultQuery = BackgroundQuery()
    var id: String
    var name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct BackgroundQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [BackgroundEntity] {
        BackgroundStore.list().filter { identifiers.contains($0.id) }.map { BackgroundEntity(id: $0.id, name: $0.name) }
    }

    func suggestedEntities() async throws -> [BackgroundEntity] {
        BackgroundStore.list().map { BackgroundEntity(id: $0.id, name: $0.name) }
    }
}

/// Configuración de cada widget (mantén presionado el widget → Editar widget).
struct UsageWidgetConfig: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Configurar widget"
    static let description = IntentDescription("Elige una o dos líneas, el diseño y la apariencia.")

    @Parameter(title: "Línea 1") var line1: AccountEntity?
    @Parameter(title: "Línea 2 (lado a lado)") var line2: AccountEntity?
    @Parameter(title: "Diseño", default: .gauge) var layout: LayoutStyle
    @Parameter(title: "Opacidad del fondo (%)", default: 100, inclusiveRange: (0, 100)) var opacity: Int
    @Parameter(title: "Color del texto", default: .auto) var textTone: TextTone
    @Parameter(title: "Imagen de fondo") var background: BackgroundEntity?

    init() {}
}

/// Tocar el medidor: refresca esa línea (ignora la caché).
struct RefreshLineIntent: AppIntent {
    static let title: LocalizedStringResource = "Actualizar línea"
    static let isDiscoverable = false

    @Parameter(title: "Línea") var accountId: String

    init() {}
    init(accountId: String) { self.accountId = accountId }

    func perform() async throws -> some IntentResult {
        let repo = UsageRepository.shared
        let result = await repo.refresh(accountId, minAge: 0)
        if result.error == nil, let account = repo.accounts.get(accountId) { LowDataNotifier.check(account, result.entry) }
        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }
}
