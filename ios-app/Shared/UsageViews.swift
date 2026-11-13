import MisDatosCore
import SwiftUI

/// Lo que se dibuja de UNA línea.
struct PanelModel: Identifiable {
    var id: String { accountId ?? title }
    var entry: UsageEntry
    var title: String
    var accountId: String?
    var forecast: Forecast = .unknown
    var lastError: String?

    var status: String { StatusLine.of(entry, forecast: forecast, lastError: lastError) }
    var isStale: Bool { Freshness.isStale(entry.timestampMillis) }

    static let placeholder = PanelModel(entry: .sample, title: "Mi línea", forecast: .enough)

    /// Arma el panel desde la caché del repositorio (sin red).
    static func load(_ account: Account, repo: UsageRepository = .shared) -> PanelModel {
        let entry = repo.cachedOrFallback(account.id)
        return PanelModel(
            entry: entry, title: account.alias, accountId: account.id,
            forecast: Forecaster.forecast(entry, history: repo.history.samples(account.id)),
            lastError: repo.cache.lastError(account.id)
        )
    }
}

/// Arco del medidor: fracciones 0…1 a lo largo del semicírculo (0 = izquierda, 1 = derecha, pasando por arriba).
struct SemiArc: Shape {
    var from: Double
    var to: Double

    func path(in rect: CGRect) -> Path {
        let radius = min(rect.width / 2, rect.height)
        let center = CGPoint(x: rect.midX, y: rect.minY + radius)
        var p = Path()
        p.addArc(center: center, radius: radius, startAngle: .degrees(180 + 180 * from),
                 endAngle: .degrees(180 + 180 * to), clockwise: false)
        return p
    }
}

/// Medidor semicircular: rojo = gastado, verde = disponible.
struct GaugeView: View {
    var entry: UsageEntry
    var palette: Palette
    var lineWidth: CGFloat = 9

    var body: some View {
        GeometryReader { geo in
            let w = min(geo.size.width, geo.size.height * 2)
            let inset = lineWidth / 2
            ZStack(alignment: .bottom) {
                Group {
                    SemiArc(from: 0, to: 1).stroke(palette.track, style: stroke)
                    if entry.unlimited {
                        SemiArc(from: 0, to: 1).stroke(palette.available, style: stroke)
                    } else if entry.totalMB > 0 {
                        let ratio = entry.usageRatio
                        // Pequeño hueco entre rojo y verde, salvo en los extremos.
                        let gap = (ratio > 0.04 && ratio < 0.96) ? 0.06 : 0
                        if ratio > 0.005 { SemiArc(from: 0, to: max(0.02, ratio - gap / 2)).stroke(palette.spent, style: stroke) }
                        if ratio < 0.995 { SemiArc(from: min(0.98, ratio + gap / 2), to: 1).stroke(palette.available, style: stroke) }
                    }
                }
                .padding(inset)
                .frame(width: w, height: w / 2 + inset)

                VStack(spacing: 0) {
                    Text(entry.remainingText)
                        .font(.system(size: w * 0.15, weight: .bold, design: .rounded))
                        .foregroundStyle(palette.primary)
                        .invalidatableContent()
                    Text(entry.subtitleText)
                        .font(.system(size: w * 0.075))
                        .foregroundStyle(palette.secondary)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(width: w * 0.72)
                .padding(.bottom, 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }

    private var stroke: StrokeStyle { StrokeStyle(lineWidth: lineWidth, lineCap: .round) }
}

/// Barra horizontal: rojo = gastado, verde = disponible.
struct UsageBar: View {
    var entry: UsageEntry
    var palette: Palette

    var body: some View {
        GeometryReader { geo in
            let ratio = entry.unlimited ? 0 : entry.usageRatio
            HStack(spacing: ratio > 0.02 && ratio < 0.98 ? 3 : 0) {
                if ratio > 0.005 { Capsule().fill(palette.spent).frame(width: max(4, geo.size.width * ratio)) }
                if ratio < 0.995 { Capsule().fill(entry.totalMB > 0 || entry.unlimited ? palette.available : palette.track) }
            }
        }
        .frame(height: 8)
    }
}

/// Un panel completo (encabezado, medidor o barra, detalle y pie). Se usa en el widget y en la app.
struct PanelView: View {
    var panel: PanelModel
    var palette: Palette
    var layout: LayoutStyle
    var compact = false
    /// Envuelve el medidor (en el widget: botón que refresca esa línea).
    var gaugeWrapper: (AnyView) -> AnyView = { $0 }
    var headerWrapper: (AnyView) -> AnyView = { $0 }

    private var p: Palette { palette.warning(panel.forecast.runsOut) }
    private var entry: UsageEntry { panel.entry }

    var body: some View {
        VStack(alignment: .leading, spacing: layout == .bar ? 4 : 2) {
            headerWrapper(AnyView(header))
            if layout == .gauge {
                gaugeWrapper(AnyView(GaugeView(entry: entry, palette: p, lineWidth: compact ? 8 : 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)))
                details
            } else {
                gaugeWrapper(AnyView(barBlock))
            }
            Text(panel.status)
                .font(.system(size: 9))
                .foregroundStyle(panel.isStale ? p.secondary.opacity(0.7) : p.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .shadow(color: p.shadow, radius: 1.5, y: 0.5)
        .opacity(panel.isStale ? 0.75 : 1)
    }

    private var header: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 0) {
                Text(panel.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(p.primary)
                Text(entry.hasPlan ? "Corte \(entry.shortCutoffDate)" : entry.cutoffDate)
                    .font(.system(size: 9)).foregroundStyle(p.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            Spacer(minLength: 0)
            if entry.hasPlan {
                Text(entry.daysLeftText)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(p.forDaysLeft(entry.daysLeft))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(p.pill))
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }

    private var details: some View {
        HStack(spacing: 6) {
            Text(entry.spentLine).foregroundStyle(p.spent)
            Spacer(minLength: 0)
            Text(entry.dailyLine).foregroundStyle(p.available)
        }
        .font(.system(size: compact ? 9 : 10, weight: .medium))
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .opacity(entry.hasPlan ? 1 : 0)
    }

    private var barBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(entry.remainingText).font(.system(size: 20, weight: .bold, design: .rounded)).foregroundStyle(p.primary)
                    .invalidatableContent()
                Text(entry.subtitleText).font(.system(size: 10)).foregroundStyle(p.secondary)
                Spacer(minLength: 0)
                if entry.hasPlan && !entry.unlimited {
                    Text("\(entry.percentUsed)% usado").font(.system(size: 10, weight: .medium)).foregroundStyle(p.spent)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            UsageBar(entry: entry, palette: p)
            details
        }
    }
}
