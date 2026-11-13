import Charts
import MisDatosCore
import SwiftUI

/// Detalle de una línea: vista previa del widget en ambos diseños, bolsas, pronóstico e historial de 14 días.
struct LineDetailView: View {
    let account: Account
    @EnvironmentObject private var model: AppModel

    private var panel: PanelModel { model.panels[account.id] ?? PanelModel(entry: .errorFallback, title: account.alias) }

    var body: some View {
        let entry = panel.entry
        List {
            Section {
                PanelView(panel: panel, palette: .lightText, layout: .gauge)
                    .padding(14).frame(height: 180)
                    .background(RoundedRectangle(cornerRadius: 20).fill(Palette.widgetBackground))
                PanelView(panel: panel, palette: .lightText, layout: .bar)
                    .padding(14).frame(height: 110)
                    .background(RoundedRectangle(cornerRadius: 20).fill(Palette.widgetBackground))
                if let msg = model.messages[account.id] {
                    Label(msg, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))

            Section("Resumen") {
                LabeledContent("Plan", value: entry.planName)
                LabeledContent("Disponible", value: entry.remainingText)
                LabeledContent("Gastado", value: "\(entry.spentShortText) (\(entry.percentUsed)%)")
                LabeledContent("Corte", value: entry.cutoffDate.isEmpty ? "—" : entry.cutoffDate)
                LabeledContent("Días restantes", value: entry.daysLeftText)
                LabeledContent("Presupuesto diario", value: entry.dailyAllowanceText)
                LabeledContent("¿Me alcanza?", value: forecastText)
                LabeledContent("Actualizado", value: Freshness.label(entry.timestampMillis))
            }

            if !entry.buckets.isEmpty {
                Section("Bolsas") {
                    ForEach(entry.buckets, id: \.self) { b in
                        VStack(alignment: .leading) {
                            Text(b.name).font(.subheadline.bold())
                            Text("\(fmt(b.availableMB, entry)) libres de \(fmt(b.totalMB, entry)) · usado \(fmt(b.consumedMB, entry))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section {
                let days = DailyUsage.fromSamples(model.repo.history.samples(account.id))
                Chart(days) { d in
                    BarMark(x: .value("Día", d.date, unit: .day), y: .value("MB", d.consumedMB))
                        .foregroundStyle(Color(red: 51 / 255, green: 214 / 255, blue: 74 / 255))
                }
                .chartXAxis { AxisMarks(values: .stride(by: .day, count: 3)) { AxisValueLabel(format: .dateTime.day().month(.abbreviated)) } }
                .frame(height: 180)
            } header: {
                Text("Consumo por día (14 días, MB)")
            } footer: {
                Text("Se arma con cada actualización (una foto por hora). Los días sin datos aparecen en cero.")
            }
        }
        .navigationTitle(account.alias)
        .toolbar {
            Button {
                Task { await model.refresh(account.id) }
            } label: {
                if model.refreshing.contains(account.id) { ProgressView() } else { Image(systemName: "arrow.clockwise") }
            }
        }
        .refreshable { await model.refresh(account.id) }
    }

    private var forecastText: String {
        switch panel.forecast {
        case .enough: "Sí, te alcanza"
        case let .runsOut(d): "Se acaba ~\(DateUtil.shortSpanish(d, .current))"
        case .unknown: "Aún sin datos"
        }
    }

    private func fmt(_ mb: Double, _ e: UsageEntry) -> String {
        mb >= Double(e.mbPerGb) ? String(format: "%.2f GB", mb / Double(e.mbPerGb)) : String(format: "%.0f MB", mb)
    }
}
