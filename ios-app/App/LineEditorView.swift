import MisDatosCore
import SwiftUI

/// Agregar o editar una línea: compañía, apodo, número y contraseña (o sesión de Movistar).
struct LineEditorView: View {
    let account: Account?
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var carrier: Carrier = .telcel
    @State private var alias = ""
    @State private var phone = ""
    @State private var password = ""
    @State private var movistarToken: String?
    @State private var showMovistarLogin = false
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Compañía") {
                    Picker("Compañía", selection: $carrier) {
                        ForEach(Carrier.allCases) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                Section("Línea") {
                    TextField("Apodo (ej. Mía, Esposa)", text: $alias)
                    TextField("Número a 10 dígitos", text: $phone).keyboardType(.numberPad).textContentType(.telephoneNumber)
                }
                switch carrier.credential {
                case .password:
                    Section {
                        SecureField(account == nil ? "Contraseña" : "Contraseña (vacío = sin cambios)", text: $password)
                            .textContentType(.password)
                    } footer: {
                        Text("Se guarda en el Keychain del iPhone y solo se envía a \(carrier.displayName).")
                    }
                case .none:
                    Section {} footer: {
                        Text("Bait entrega el consumo solo con el número, sin contraseña. Cualquiera que conozca tu número puede consultarlo en mibait.com; esta app no cambia eso.")
                    }
                case .webSession:
                    Section {
                        SecureField(account == nil ? "Contraseña de Mi Movistar (opcional, para auto-renovar)" : "Contraseña (vacío = conservar guardada)", text: $password)
                            .textContentType(.password)
                        Button(movistarToken == nil ? "Iniciar sesión en Movistar" : "Sesión capturada ✓ (volver a iniciar)") {
                            showMovistarLogin = true
                        }
                    } footer: {
                        Text("Si escribes tu contraseña se guarda en el Keychain para rellenar y renovar tu sesión automáticamente cuando Movistar la caduque. (Beta)")
                    }
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle(account == nil ? "Nueva línea" : "Editar línea")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Guardar y actualizar") { save() }.disabled(saving)
                }
            }
            .sheet(isPresented: $showMovistarLogin) {
                MovistarLoginView(
                    phone: phone,
                    password: password.isEmpty ? (account.flatMap { model.repo.accounts.webPassword($0.id) } ?? "") : password
                ) { token in
                    movistarToken = token
                    showMovistarLogin = false
                }
            }
            .onAppear {
                if let account {
                    carrier = account.carrier
                    alias = account.alias
                    phone = account.phone
                }
            }
        }
    }

    private func save() {
        let digits = Phone.normalize(phone)
        guard digits.count == 10 else { error = "Escribe el número a 10 dígitos"; return }
        let item = Account(id: account?.id ?? UUID().uuidString,
                           alias: alias.trimmingCharacters(in: .whitespaces).isEmpty ? "Mi línea" : alias, phone: digits, carrier: carrier)
        if carrier == .movistar && movistarToken == nil && (account?.carrier != .movistar || model.repo.accounts.secret(item.id) == nil) {
            if !password.isEmpty {
                // Escribió su contraseña pero aún no abrió el portal: lo abrimos para que se rellene y capture el token sola.
                showMovistarLogin = true
                return
            }
            error = "Inicia sesión en Movistar para guardar la línea"
            return
        }
        let secret: String? = switch carrier.credential {
        case .password: password
        case .none: nil
        case .webSession: movistarToken
        }
        do {
            saving = true
            try model.save(item, secret: secret, webPassword: carrier == .movistar ? password : nil)
            dismiss()
            Task { await model.refresh(item.id) }
        } catch {
            saving = false
            self.error = error.localizedDescription
        }
    }
}
