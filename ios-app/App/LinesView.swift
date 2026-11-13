import MisDatosCore
import SwiftUI

/// Pantalla principal: líneas guardadas con su vista previa.
struct LinesView: View {
    @EnvironmentObject private var model: AppModel
    @State private var editing: Account?
    @State private var adding = false
    @State private var showBackgrounds = false
    @State private var notificationsAsked = UserDefaults.standard.bool(forKey: "notificationsAsked")

    var body: some View {
        NavigationStack {
            List {
                if model.accounts.isEmpty {
                    ContentUnavailableView("Sin líneas", systemImage: "simcard",
                                           description: Text("Agrega una línea de Telcel, Bait, Movistar o AT&T."))
                }
                ForEach(model.accounts) { account in
                    NavigationLink(value: account) { row(account) }
                        .swipeActions {
                            Button(role: .destructive) { model.delete(account.id) } label: { Label("Borrar", systemImage: "trash") }
                            Button { editing = account } label: { Label("Editar", systemImage: "pencil") }.tint(.blue)
                        }
                }
                Section {
                    if !notificationsAsked {
                        Button("Activar aviso de datos bajos") {
                            Task {
                                _ = await LowDataNotifier.requestPermission()
                                UserDefaults.standard.set(true, forKey: "notificationsAsked")
                                notificationsAsked = true
                            }
                        }
                    }
                    Button("Imágenes de fondo del widget") { showBackgrounds = true }
                } footer: {
                    Text("Para agregar el widget: mantén presionada la pantalla de inicio → + → Mis Datos MX. Para elegir líneas, diseño u opacidad: mantén presionado el widget → Editar widget. Toca el medidor para actualizar.\n\nApp no oficial: usa los mismos servicios que la web de cada compañía.")
                }
            }
            .navigationTitle("Mis Datos MX")
            .navigationDestination(for: Account.self) { LineDetailView(account: $0) }
            .navigationDestination(item: $model.deepLinkAccount) { LineDetailView(account: $0) }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { adding = true } label: { Image(systemName: "plus") }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button { Task { await model.refreshAll() } } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(!model.refreshing.isEmpty || model.accounts.isEmpty)
                }
            }
            .refreshable { await model.refreshAll() }
            .sheet(isPresented: $adding) { LineEditorView(account: nil) }
            .sheet(item: $editing) { LineEditorView(account: $0) }
            .sheet(isPresented: $showBackgrounds) { BackgroundsView() }
        }
    }

    private func row(_ account: Account) -> some View {
        let panel = model.panels[account.id] ?? PanelModel(entry: .errorFallback, title: account.alias)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(account.carrier.displayName).font(.caption.bold())
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                Text(account.phone).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if model.refreshing.contains(account.id) { ProgressView().controlSize(.small) }
            }
            PanelView(panel: panel, palette: .lightText, layout: .gauge)
                .padding(12)
                .frame(height: 165)
                .background(RoundedRectangle(cornerRadius: 18).fill(Palette.widgetBackground))
                .onTapGesture { Task { await model.refresh(account.id) } }
            if let msg = model.messages[account.id] {
                Label(msg, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 4)
    }
}
