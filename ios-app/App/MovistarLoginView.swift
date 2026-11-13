import MisDatosCore
import SwiftUI
import WebKit

/// Abre el portal real de Mi Movistar para que el usuario inicie sesión (reCAPTCHA v3 impide hacerlo
/// desde código) y captura el token `p_id` (`content.ec_auth` de POST /login-register/authenticate).
/// El token se entrega a quien abrió la vista; NUNCA se escribe en logs ni se muestra.
struct MovistarLoginView: View {
    var onToken: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text("Inicia sesión como siempre. En cuanto entres, la app guarda tu sesión y regresa sola.")
                    .font(.footnote).foregroundStyle(.secondary).padding()
                MovistarWebView(onToken: onToken)
            }
            .navigationTitle("Mi Movistar")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } } }
        }
    }
}

struct MovistarWebView: UIViewRepresentable {
    static let loginURL = URL(string: "https://mi.movistar.com.mx/login")!
    var onToken: (String) -> Void

    /// Envuelve fetch y XMLHttpRequest para leer la respuesta de /login-register/authenticate.
    static let captureScript = """
    (function () {
      function report(url, text) {
        try {
          if (String(url).indexOf('/login-register/authenticate') === -1) return;
          var json = JSON.parse(text);
          var tok = json && json.content && json.content.ec_auth;
          if (tok) window.webkit.messageHandlers.misdatos.postMessage({ type: 'token', value: String(tok) });
        } catch (e) {}
      }
      var origFetch = window.fetch;
      if (origFetch) {
        window.fetch = function (input, init) {
          var url = (input && input.url) || input;
          return origFetch.apply(this, arguments).then(function (resp) {
            try { resp.clone().text().then(function (t) { report(url, t); }); } catch (e) {}
            return resp;
          });
        };
      }
      var open = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function (method, url) {
        this.__misdatosUrl = url;
        this.addEventListener('load', function () { try { report(this.__misdatosUrl, this.responseText); } catch (e) {} });
        return open.apply(this, arguments);
      };
    })();
    """

    func makeCoordinator() -> Coordinator { Coordinator(onToken: onToken) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Datos no persistentes: cada inicio de sesión es limpio y no quedan cookies del portal en el iPhone.
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "misdatos")
        config.userContentController.addUserScript(WKUserScript(source: Self.captureScript, injectionTime: .atDocumentStart,
                                                                forMainFrameOnly: false))
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.load(URLRequest(url: Self.loginURL))
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "misdatos")
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        let onToken: (String) -> Void
        private var delivered = false

        init(onToken: @escaping (String) -> Void) { self.onToken = onToken }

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
        }

        private func deliver(_ token: String) {
            let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, t != "null", !delivered else { return }
            delivered = true
            DispatchQueue.main.async { self.onToken(t) }
        }
    }
}
