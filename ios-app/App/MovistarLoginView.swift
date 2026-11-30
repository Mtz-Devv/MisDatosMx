import MisDatosCore
import SwiftUI
import WebKit

/// Abre el portal real de Mi Movistar para que el usuario inicie sesión (reCAPTCHA v3 impide hacerlo
/// desde código) y captura el token `p_id` (`content.ec_auth` de POST /login-register/authenticate).
/// Conserva las cookies del portal (`WKWebsiteDataStore.default()`) y, si se guardó la contraseña en el
/// Keychain, rellena y envía el formulario automáticamente para que la sesión se renueve sola.
/// El token y la contraseña NUNCA se escriben en logs ni se muestran.
struct MovistarLoginView: View {
    var phone: String = ""
    var password: String = ""
    var onToken: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text("Inicia sesión como siempre. En cuanto entres, la app guarda tu sesión y regresa sola.")
                    .font(.footnote).foregroundStyle(.secondary).padding()
                MovistarWebView(phone: phone, password: password, onToken: onToken)
            }
            .navigationTitle("Mi Movistar")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } } }
        }
    }
}

struct MovistarWebView: UIViewRepresentable {
    static let loginURL = URL(string: "https://mi.movistar.com.mx/login")!
    var phone: String = ""
    var password: String = ""
    var onToken: (String) -> Void

    /// Envuelve fetch, XMLHttpRequest y almacenamiento del navegador para detectar `p_id` / `ec_auth` en cuanto exista.
    static let captureScript = """
    (function () {
      function sendToken(tok) {
        if (!tok || typeof tok !== 'string') return;
        var clean = tok.trim();
        if (!clean || clean === 'null' || clean === 'undefined') return;
        try {
          window.webkit.messageHandlers.misdatos.postMessage({ type: 'token', value: clean });
        } catch (e) {}
      }
      function report(url, text) {
        try {
          if (String(url).indexOf('/login-register/authenticate') === -1) return;
          var json = JSON.parse(text);
          var tok = json && json.content && json.content.ec_auth;
          if (tok) sendToken(String(tok));
        } catch (e) {}
      }
      function checkExistingSession() {
        try {
          if (typeof p_id !== 'undefined' && p_id) sendToken(String(p_id));
          var fromQuery = new URLSearchParams(location.search).get('p_id');
          if (fromQuery) sendToken(fromQuery);
          var keys = ['p_id', 'ec_auth', 'token'];
          for (var i = 0; i < keys.length; i++) {
            var k = keys[i];
            var s = (window.sessionStorage && sessionStorage.getItem(k)) || (window.localStorage && localStorage.getItem(k));
            if (s && s.length > 8) sendToken(s);
          }
          var m = document.cookie.match(/(?:^|;\\s*)(?:p_id|ec_auth)=([^;]+)/);
          if (m && m[1]) sendToken(decodeURIComponent(m[1]));
        } catch (e) {}
      }
      var origFetch = window.fetch;
      if (origFetch) {
        window.fetch = function (input, init) {
          var url = (input && input.url) || input;
          try {
            var h = init && init.headers;
            var auth = h && (h.Authorization || h.authorization || (h.get && h.get('Authorization')));
            if (auth && String(url).indexOf('-controller/') !== -1) sendToken(String(auth));
          } catch (e) {}
          return origFetch.apply(this, arguments).then(function (resp) {
            try { resp.clone().text().then(function (t) { report(url, t); }); } catch (e) {}
            return resp;
          });
        };
      }
      var open = XMLHttpRequest.prototype.open;
      var setHeader = XMLHttpRequest.prototype.setRequestHeader;
      XMLHttpRequest.prototype.open = function (method, url) {
        this.__misdatosUrl = url;
        this.addEventListener('load', function () { try { report(this.__misdatosUrl, this.responseText); } catch (e) {} });
        return open.apply(this, arguments);
      };
      XMLHttpRequest.prototype.setRequestHeader = function (name, value) {
        try {
          if (String(name).toLowerCase() === 'authorization' && String(this.__misdatosUrl || '').indexOf('-controller/') !== -1) {
            sendToken(String(value));
          }
        } catch (e) {}
        return setHeader.apply(this, arguments);
      };
      document.addEventListener('DOMContentLoaded', checkExistingSession);
      window.addEventListener('load', checkExistingSession);
    })();
    """

    /// Rellena número y contraseña (si se proporcionaron) y dispara el botón de entrar una sola vez por carga.
    static func autoFillScript(phone: String, password: String) -> String? {
        let digits = Phone.normalize(phone)
        guard digits.count == 10 || !password.isEmpty,
              let phoneJSON = try? String(data: JSONEncoder().encode(digits), encoding: .utf8),
              let passJSON = try? String(data: JSONEncoder().encode(password), encoding: .utf8) else { return nil }
        return """
        (function () {
          if (window.__misdatosAutoFilled) return;
          var phone = \(phoneJSON);
          var pass = \(passJSON);
          function setInput(el, val) {
            if (!el || !val) return false;
            var setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value');
            if (setter && setter.set) setter.set.call(el, val); else el.value = val;
            el.dispatchEvent(new Event('input', { bubbles: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
            el.dispatchEvent(new Event('blur', { bubbles: true }));
            return true;
          }
          function tryFill() {
            if (window.__misdatosAutoFilled) return;
            var userEl = document.querySelector('input[type="tel"], input[name*="user" i], input[id*="user" i], input[name*="phone" i], input[id*="phone" i], input[name*="dn" i], input[maxlength="10"], input[type="text"]:not([readonly])');
            var passEl = document.querySelector('input[type="password"]');
            if (!userEl && !passEl) return;
            if (phone && userEl && !userEl.value) setInput(userEl, phone);
            if (pass && passEl && !passEl.value) setInput(passEl, pass);
            if (phone && pass && userEl && passEl && userEl.value && passEl.value) {
              window.__misdatosAutoFilled = true;
              setTimeout(function () {
                var btn = document.querySelector('button[type="submit"], input[type="submit"], #btn-login, .btn-login, button[id*="login" i], button[class*="login" i]');
                if (btn && !btn.disabled) btn.click();
              }, 600);
            }
          }
          tryFill();
          setTimeout(tryFill, 500);
          setTimeout(tryFill, 1500);
        })();
        """
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(phone: phone, password: password, onToken: onToken)
    }

    func makeUIView(context: Context) -> WKWebView {
        Self.makeWebView(coordinator: context.coordinator)
    }

    static func makeWebView(coordinator: Coordinator) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Almacenamiento persistente: conserva las cookies de sesión de Mi Movistar y de Cloudflare
        // para que el portal mantenga la cuenta abierta entre consultas.
        config.websiteDataStore = .default()
        config.userContentController.add(coordinator, name: "misdatos")
        config.userContentController.addUserScript(WKUserScript(source: Self.captureScript, injectionTime: .atDocumentStart,
                                                                forMainFrameOnly: false))
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = coordinator
        web.load(URLRequest(url: Self.loginURL))
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "misdatos")
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        let phone: String
        let password: String
        let onToken: (String) -> Void
        private var delivered = false

        init(phone: String = "", password: String = "", onToken: @escaping (String) -> Void) {
            self.phone = phone
            self.password = password
            self.onToken = onToken
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], body["type"] as? String == "token",
                  let token = body["value"] as? String else { return }
            deliver(token)
        }

        /// Algunas versiones del portal llevan el token en la URL (…?p_id=…).
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let url = action.request.url, let token = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "p_id" })?.value {
                deliver(token)
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // La llave para descifrar (guardString) está en la página: se guarda para no descargarla después.
            webView.evaluateJavaScript("typeof guardString !== 'undefined' ? String(guardString) : ''") { value, _ in
                if let s = value as? String, let key = MovistarClient.decodeGuardString(s) {
                    UserDefaultsKeyCache(defaults: AppGroup.defaults).put(MovistarClient.guardKeyName, key)
                }
            }
            // Otras versiones dejan el token en una variable global.
            webView.evaluateJavaScript("typeof p_id !== 'undefined' ? String(p_id) : (new URLSearchParams(location.search).get('p_id') || '')") { [weak self] value, _ in
                if let s = value as? String { self?.deliver(s) }
            }
            let digits = Phone.normalize(phone)
            if !delivered && digits.count == 10 && !password.isEmpty {
                // Cuando se abrió sin contraseña previa, el usuario aún no puede iniciar sesión; solo pre-rellenamos si hay datos.
            }
            if !delivered, let script = MovistarWebView.autoFillScript(phone: phone, password: password) {
                webView.evaluateJavaScript(script, completionHandler: nil)
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            onNavigationFailure?()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            onNavigationFailure?()
        }

        var onNavigationFailure: (() -> Void)?

        private func deliver(_ token: String) {
            let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, t != "null", t != "undefined", !delivered else { return }
            delivered = true
            DispatchQueue.main.async { self.onToken(t) }
        }
    }
}

/// Renueva en segundo plano (dentro de la app) el token `p_id` de Movistar usando un WKWebView oculto
/// con las cookies persistentes del portal y, si hace falta, las credenciales guardadas en el Keychain.
@MainActor
enum MovistarSilentRelogin {
    private static var inFlight: Set<String> = []
    private static var lastAttempt: [String: Date] = [:]
    /// Enfriamiento mínimo entre intentos automáticos de renovación para la misma línea (evita bloqueos si la contraseña cambió).
    static let cooldown: TimeInterval = 5 * 60

    static func canAttempt(accountId: String, now: Date = Date()) -> Bool {
        guard !inFlight.contains(accountId) else { return false }
        if let last = lastAttempt[accountId], now.timeIntervalSince(last) < cooldown { return false }
        return true
    }

    static func resetCooldown(accountId: String) {
        lastAttempt.removeValue(forKey: accountId)
    }

    static func renewToken(accountId: String, phone: String, password: String?, timeout: TimeInterval = 15) async -> String? {
        let digits = Phone.normalize(phone)
        guard digits.count == 10, canAttempt(accountId: accountId) else { return nil }
        inFlight.insert(accountId)
        lastAttempt[accountId] = Date()
        defer { inFlight.remove(accountId) }

        return await withCheckedContinuation { continuation in
            var finished = false
            var webView: WKWebView?
            var retainedCoordinator: MovistarWebView.Coordinator?
            var timeoutTask: Task<Void, Never>?

            @MainActor func complete(_ token: String?) {
                guard !finished else { return }
                finished = true
                timeoutTask?.cancel()
                timeoutTask = nil
                webView?.stopLoading()
                webView?.navigationDelegate = nil
                webView?.configuration.userContentController.removeScriptMessageHandler(forName: "misdatos")
                webView = nil
                _ = retainedCoordinator
                retainedCoordinator = nil
                continuation.resume(returning: token)
            }

            let coord = MovistarWebView.Coordinator(phone: digits, password: password ?? "") { token in
                Task { @MainActor in complete(token) }
            }
            coord.onNavigationFailure = {
                Task { @MainActor in complete(nil) }
            }
            retainedCoordinator = coord
            webView = MovistarWebView.makeWebView(coordinator: coord)

            timeoutTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                if !Task.isCancelled { complete(nil) }
            }
        }
    }
}

// MARK: - Inicio de sesión web en Mi AT&T (F5 Bot Protection en /api/auth/login)

/// Abre el portal oficial de Mi AT&T (`miattweb.att.com.mx/login`) para que el usuario inicie sesión directamente
/// y captura el JWT de sesión + `subscriber_type` sin mostrarlos ni escribirlos en logs.
struct ATTLoginView: View {
    var phone: String = ""
    var onSession: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text("Inicia sesión en Mi AT&T. En cuanto entres a tu cuenta, la app guardará tu sesión y regresará sola.")
                    .font(.footnote).foregroundStyle(.secondary).padding()
                ATTWebView(phone: phone, onSession: onSession)
            }
            .navigationTitle("Mi AT&T")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } } }
        }
    }
}

struct ATTWebView: UIViewRepresentable {
    /// El portal Mi AT&T usa `useHash: true` y carga `LoginModule` directamente en la raíz (`/`).
    static let loginURL = URL(string: "https://miattweb.att.com.mx/")!
    var phone: String = ""
    var onSession: (String) -> Void

    /// Escucha respuestas de autenticación y escrituras en `localStorage` (`AUTH_TOKEN` + `userInfo`)
    /// junto con `<meta name="__sk">` para reconstruir el JWT en Swift.
    static let captureScript = """
    (function () {
      function getSk() {
        try {
          var m = document.querySelector('meta[name="__sk"]');
          if (m && m.getAttribute('content')) return m.getAttribute('content');
          if (window.__sk) return String(window.__sk);
        } catch (e) {}
        return '';
      }
      function getUserInfo() {
        try { return (window.localStorage && localStorage.getItem('userInfo')) || ''; } catch (e) { return ''; }
      }
      function postPayload(payload) {
        try { window.webkit.messageHandlers.misdatosAtt.postMessage(payload); } catch (e) {}
      }
      function isAuthEndpoint(url) {
        var u = String(url || '');
        return u.indexOf('/api/auth/login') !== -1 || u.indexOf('/api/util/validateATTMEXOTP') !== -1;
      }
      function isBalanceEndpoint(url) {
        var u = String(url || '');
        return u.indexOf('/api/users/fetchUserBalances') !== -1 || u.indexOf('/api/att/users/fetchFenixBalances') !== -1;
      }
      function handleResponse(url, status, text) {
        if (status !== 200) return;
        if (isAuthEndpoint(url) && text) {
          setTimeout(function () {
            postPayload({
              type: 'loginResponse',
              body: String(text),
              authToken: (window.localStorage && localStorage.getItem('AUTH_TOKEN')) || '',
              sk: getSk(),
              userInfo: getUserInfo()
            });
          }, 150);
        } else if (isBalanceEndpoint(url)) {
          var tok = (window.localStorage && localStorage.getItem('AUTH_TOKEN')) || '';
          if (tok) {
            postPayload({
              type: 'activeSession',
              authToken: tok,
              sk: getSk(),
              userInfo: getUserInfo()
            });
          }
        }
      }
      try {
        var origSetItem = Storage.prototype.setItem;
        Storage.prototype.setItem = function (key, value) {
          origSetItem.apply(this, arguments);
          if (key === 'AUTH_TOKEN' && value) {
            // Espera breve para que Angular termine de guardar también `userInfo` (`subscriber_type`).
            setTimeout(function () {
              postPayload({
                type: 'storageToken',
                authToken: String(value),
                sk: getSk(),
                userInfo: getUserInfo()
              });
            }, 450);
          } else if (key === 'userInfo' && value) {
            var tok = (window.localStorage && localStorage.getItem('AUTH_TOKEN')) || '';
            if (tok) {
              postPayload({
                type: 'storageToken',
                authToken: tok,
                sk: getSk(),
                userInfo: String(value)
              });
            }
          }
        };
      } catch (e) {}
      var origFetch = window.fetch;
      if (origFetch) {
        window.fetch = function (input) {
          var url = (input && input.url) || input;
          return origFetch.apply(this, arguments).then(function (resp) {
            try { resp.clone().text().then(function (t) { handleResponse(url, resp.status, t); }); } catch (e) {}
            return resp;
          });
        };
      }
      var open = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function (method, url) {
        this.__misdatosAttUrl = url;
        this.addEventListener('load', function () {
          try { handleResponse(this.__misdatosAttUrl, this.status, this.responseText); } catch (e) {}
        });
        return open.apply(this, arguments);
      };
    })();
    """

    /// Pre-rellena únicamente el número a 10 dígitos si ya se capturó en el formulario (sin enviar automáticamente).
    static func prefillPhoneScript(phone: String) -> String? {
        let digits = Phone.normalize(phone)
        guard digits.count == 10,
              let phoneJSON = try? String(data: JSONEncoder().encode(digits), encoding: .utf8) else { return nil }
        return """
        (function () {
          if (window.__misdatosAttPhoneFilled) return;
          var phone = \(phoneJSON);
          function tryFillPhone() {
            if (window.__misdatosAttPhoneFilled) return;
            var el = document.querySelector('input[type="tel"], input[maxlength="10"], input[name*="msisdn" i], input[name*="phone" i], input[type="text"]:not([readonly])');
            if (!el || el.value) return;
            var setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value');
            if (setter && setter.set) setter.set.call(el, phone); else el.value = phone;
            el.dispatchEvent(new Event('input', { bubbles: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
            window.__misdatosAttPhoneFilled = true;
          }
          tryFillPhone();
          setTimeout(tryFillPhone, 600);
          setTimeout(tryFillPhone, 1500);
        })();
        """
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(phone: phone, onSession: onSession)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.userContentController.add(context.coordinator, name: "misdatosAtt")
        config.userContentController.addUserScript(WKUserScript(source: Self.captureScript, injectionTime: .atDocumentStart,
                                                                forMainFrameOnly: false))
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.load(URLRequest(url: Self.loginURL))
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "misdatosAtt")
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        let phone: String
        let onSession: (String) -> Void
        private var delivered = false

        init(phone: String, onSession: @escaping (String) -> Void) {
            self.phone = phone
            self.onSession = onSession
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard !delivered, let dict = message.body as? [String: Any] else { return }
            let authToken = dict["authToken"] as? String
            let bodyText = dict["body"] as? String
            let sk = dict["sk"] as? String
            let userInfo = dict["userInfo"] as? String

            if let encoded = ATTClient.encodeWebSession(
                authTokenEncrypted: authToken,
                loginResponseBody: bodyText.map { Data($0.utf8) },
                sessionKey: sk,
                userInfoJSON: userInfo
            ) {
                delivered = true
                DispatchQueue.main.async { self.onSession(encoded) }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if !delivered, let script = ATTWebView.prefillPhoneScript(phone: phone) {
                webView.evaluateJavaScript(script, completionHandler: nil)
            }
        }
    }
}
