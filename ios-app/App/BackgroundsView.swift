import PhotosUI
import SwiftUI
import WidgetKit

/// Imágenes de la galería que luego se eligen en cada widget (Editar widget → Imagen de fondo).
struct BackgroundsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var items = BackgroundStore.list()
    @State private var selection: PhotosPickerItem?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    PhotosPicker(selection: $selection, matching: .images) { Label("Elegir imagen", systemImage: "photo.badge.plus") }
                } footer: {
                    Text("Luego mantén presionado el widget → Editar widget → Imagen de fondo. Con color de texto Automático se usa texto oscuro sobre imágenes claras.")
                }
                ForEach(items) { item in
                    HStack {
                        if let image = BackgroundStore.image(item.id) {
                            Image(uiImage: image).resizable().scaledToFill().frame(width: 64, height: 40).clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        Text(item.name)
                        Spacer()
                        Text(item.isLight ? "Clara" : "Oscura").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .onDelete { idx in
                    idx.map { items[$0].id }.forEach(BackgroundStore.delete)
                    items = BackgroundStore.list()
                    WidgetCenter.shared.reloadAllTimelines()
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Fondos del widget")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Listo") { dismiss() } } }
            .onChange(of: selection) { _, item in
                guard let item else { return }
                Task {
                    do {
                        guard let data = try await item.loadTransferable(type: Data.self), let image = UIImage(data: data) else { return }
                        try BackgroundStore.add(image, name: "Fondo \(items.count + 1)")
                        items = BackgroundStore.list()
                        WidgetCenter.shared.reloadAllTimelines()
                    } catch {
                        self.error = error.localizedDescription
                    }
                    selection = nil
                }
            }
        }
    }
}
