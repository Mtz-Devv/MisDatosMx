import MisDatosCore
import SwiftUI
import WidgetKit

struct UsageTimelineEntry: TimelineEntry {
    var date: Date
    var panels: [PanelModel]
    var config: UsageWidgetConfig
    var background: BackgroundImage?
}

/// iOS decide cuándo refresca el widget (no hay garantía de cada 30 min como en Android).
/// En cada timeline: se consulta a la compañía solo si el dato tiene más de 25 min, una línea a la vez.
struct UsageProvider: AppIntentTimelineProvider {
    static let refreshInterval: TimeInterval = 30 * 60
    static let minAge: TimeInterval = 25 * 60

    func placeholder(in context: Context) -> UsageTimelineEntry {
        UsageTimelineEntry(date: Date(), panels: [.placeholder], config: UsageWidgetConfig())
    }

    func snapshot(for configuration: UsageWidgetConfig, in context: Context) async -> UsageTimelineEntry {
        if context.isPreview && AccountStore().list().isEmpty { return placeholder(in: context) }
        return makeEntry(configuration, accounts(for: configuration, family: context.family))
    }

    func timeline(for configuration: UsageWidgetConfig, in context: Context) async -> Timeline<UsageTimelineEntry> {
        let accounts = accounts(for: configuration, family: context.family)
        var retrySoon = false
        for account in accounts {
            let result = await UsageRepository.shared.refresh(account.id, minAge: Self.minAge)
            retrySoon = retrySoon || result.retryable
            if result.error == nil { LowDataNotifier.check(account, result.entry) }
        }
        let entry = makeEntry(configuration, accounts)
        // Si falló la red, se pide volver pronto; un error de contraseña espera el ciclo normal.
        let next = Date().addingTimeInterval(retrySoon ? 10 * 60 : Self.refreshInterval)
        return Timeline(entries: [entry], policy: .after(next))
    }

    private func accounts(for config: UsageWidgetConfig, family: WidgetFamily) -> [Account] {
        let store = AccountStore()
        let all = store.list()
        var ids = [config.line1?.id, config.line2?.id].compactMap { $0 }
        if ids.isEmpty { ids = all.prefix(family == .systemSmall ? 1 : 2).map(\.id) }
        // En el widget chico solo cabe una línea.
        if family == .systemSmall { ids = Array(ids.prefix(1)) }
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }.compactMap { store.get($0) }
    }

    private func makeEntry(_ config: UsageWidgetConfig, _ accounts: [Account]) -> UsageTimelineEntry {
        let panels = accounts.map { PanelModel.load($0) }
        let bg = config.background.flatMap { e in BackgroundStore.list().first { $0.id == e.id } }
        return UsageTimelineEntry(date: Date(), panels: panels, config: config, background: bg)
    }
}

struct UsageWidgetView: View {
    var entry: UsageTimelineEntry
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetFamily) private var family

    private var palette: Palette {
        let dark = TextToneResolver.useDarkText(
            tone: entry.config.textTone, opacityPercent: entry.config.opacity, hasImage: entry.background != nil,
            imageIsLight: entry.background?.isLight ?? false, systemIsLight: scheme == .light
        )
        return dark ? .darkText : .lightText
    }

    var body: some View {
        Group {
            if entry.panels.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "antenna.radiowaves.left.and.right").font(.title2)
                    Text("Abre Mis Datos MX y agrega una línea").font(.caption).multilineTextAlignment(.center)
                }
                .foregroundStyle(palette.primary)
            } else {
                HStack(spacing: 14) {
                    ForEach(entry.panels) { panel in
                        PanelView(
                            panel: panel, palette: palette, layout: entry.config.layout, compact: entry.panels.count > 1,
                            gaugeWrapper: { content in
                                guard let id = panel.accountId else { return content }
                                return AnyView(Button(intent: RefreshLineIntent(accountId: id)) { content }.buttonStyle(.plain))
                            },
                            headerWrapper: { content in
                                guard family != .systemSmall, let id = panel.accountId,
                                      let url = URL(string: "misdatos://line/\(id)") else { return content }
                                return AnyView(Link(destination: url) { content })
                            }
                        )
                    }
                }
            }
        }
        .padding(family == .systemSmall ? 12 : 14)
        .widgetURL(URL(string: "misdatos://line/\(entry.panels.first?.accountId ?? "")"))
        .containerBackground(for: .widget) { background }
    }

    @ViewBuilder private var background: some View {
        let opacity = Double(min(100, max(0, entry.config.opacity))) / 100
        if let bg = entry.background, let image = BackgroundStore.image(bg.id) {
            Image(uiImage: image).resizable().scaledToFill().opacity(opacity)
        } else {
            Palette.widgetBackground.opacity(opacity)
        }
    }
}

struct MisDatosWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: WidgetKinds.usage, intent: UsageWidgetConfig.self, provider: UsageProvider()) { entry in
            UsageWidgetView(entry: entry)
        }
        .configurationDisplayName("Mis Datos MX")
        .description("GB disponibles, consumo, días restantes y fecha de corte. Toca el medidor para actualizar.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

@main
struct MisDatosWidgetBundle: WidgetBundle {
    var body: some Widget { MisDatosWidget() }
}

#Preview(as: .systemMedium) {
    MisDatosWidget()
} timeline: {
    UsageTimelineEntry(date: Date(), panels: [.placeholder, .placeholder], config: UsageWidgetConfig())
}
