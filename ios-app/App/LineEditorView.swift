import MisDatosCore
import SwiftUI

/// Agregar o editar una línea: compañía, apodo, número y contraseña (o sesión web de Movistar / AT&T).
struct LineEditorView: View {
    let account: Account?
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var carrier: Carrier = .telcel
    @State private var alias = ""
    @State private var phone = ""
    @State private var password = ""
    @State private var webToken: String?
    @State private var showMovistarLogin = false
    @State private var showATTLogin = false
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
                    .onChange(of: carrier) { _, _ in
                        webToken = nil
                        error = nil
                    }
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
                    EmptyView()
                case .webSession:
                    if carrier == .movistar {
                        Section {
                            SecureField(account == nil ? "Contraseña de Mi Movistar (opcional, para auto-renovar)" : "Contraseña (vacío = conservar guardada)", text: $password)
                                .textContentType(.password)
                            Button(webToken == nil ? "Iniciar sesión en Movistar" : "Sesión capturada ✓ (volver a iniciar)") {
                                showMovistarLogin = true
                            }
                        } footer: {
                            Text("Si escribes tu contraseña se guarda en el Keychain para rellenar y renovar tu sesión automáticamente cuando Movistar la caduque. (Beta)")
                        }
                    } else {
                        Section {
                            Button(webToken == nil ? "Iniciar sesión en AT&T" : "Sesión capturada ✓ (volver a iniciar)") {
                                showATTLogin = true
                            }
                        } footer: {
                            Text("AT&T protege su inicio de sesión contra bots: inicia sesión una vez en su portal dentro de la app. El widget actualizará tu consumo automáticamente mientras tu sesión siga activa.")
                        }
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
                    webToken = token
                    showMovistarLogin = false
                }
            }
            .sheet(isPresented: $showATTLogin) {
                ATTLoginView(phone: phone) { sessionSecret in
                    webToken = sessionSecret
                    showATTLogin = false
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
        if carrier == .movistar && webToken == nil && (account?.carrier != .movistar || model.repo.accounts.secret(item.id) == nil) {
            if !password.isEmpty {
                showMovistarLogin = true
                return
            }
            error = "Inicia sesión en Movistar para guardar la línea"
            return
        }
        if carrier == .att && webToken == nil {
            let existingSecret = (account?.carrier == .att) ? model.repo.accounts.secret(item.id) : nil
            if !ATTClient.hasValidStoredSession(existingSecret) {
                showATTLogin = true
                return
            }
        }
        let secret: String? = switch carrier.credential {
        case .password: password
        case .none: nil
        case .webSession: webToken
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
