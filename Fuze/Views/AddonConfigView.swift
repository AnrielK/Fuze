import SwiftUI
import WebKit

/// Úprava nainstalovaného addonu přímo v aplikaci:
/// - volby z manifestu (Stremio SDK) jako formulář, hodnoty se zakódují do adresy,
/// - stránka s nastavením addonu otevřená v aplikaci; tlačítko instalace se zachytí a addon se nahradí,
/// - ruční úprava adresy manifestu.
struct AddonConfigView: View {
    @Environment(AddonStore.self) private var store
    @Environment(Ambient.self) private var ambient
    @Environment(\.dismiss) private var dismiss
    let base: String

    @State private var values: [String: String] = [:]
    @State private var original: [String: Any] = [:]
    @State private var address = ""
    @State private var loaded = false
    @State private var saving = false
    @State private var message: String?
    @State private var showingPage = false
    @State private var revealAddress = false

    private var addon: Addon? { store.installed.first { $0.base == base } }
    private var fields: [Manifest.ConfigField] { addon?.manifest.config ?? [] }

    var body: some View {
        Form {
            if let addon {
                Section {
                    LabeledContent("Doplněk", value: addon.manifest.name)
                    if let version = addon.manifest.version { LabeledContent("Verze", value: version) }
                    LabeledContent("Server", value: URL(string: base)?.host() ?? "")
                }
            }

            if !fields.isEmpty {
                Section {
                    ForEach(fields, id: \.key) { field in fieldRow(field) }
                    Button(saving ? "Ukládám…" : "Uložit nastavení") { Task { await saveFields() } }
                        .disabled(saving || missingRequired)
                } header: {
                    Text("Nastavení")
                } footer: {
                    Text("Volby, které doplněk nabízí. Uloží se do jeho adresy a doplněk se znovu načte; widgety a pořadí zůstanou.")
                }
            }

            if addon?.manifest.isConfigurable == true || fields.isEmpty {
                Section {
                    Button("Otevřít stránku nastavení", systemImage: "slider.horizontal.3") { showingPage = true }
                } footer: {
                    Text("Otevře nastavení doplňku z jeho webu přímo v aplikaci. Po stisknutí instalace se doplněk sám aktualizuje na novou adresu, nic se nekopíruje.")
                }
            }

            Section {
                if revealAddress {
                    TextField("https://…/manifest.json", text: $address, axis: .vertical)
                        .font(.footnote.monospaced())
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } else {
                    // Skrytá: jen server, zbytek (může obsahovat token) zakrytý.
                    Text("https://\(URL(string: address)?.host() ?? "…")/••••••/manifest.json")
                        .font(.footnote.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Toggle("Zobrazit adresu", isOn: $revealAddress)
                HStack {
                    Button("Vložit ze schránky", systemImage: "doc.on.clipboard") {
                        if let text = UIPasteboard.general.string { address = text }
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                    Button(saving ? "Ukládám…" : "Uložit adresu") { Task { await apply(address) } }
                        .buttonStyle(.borderless)
                        .disabled(saving || address.isEmpty || address == base + "/manifest.json")
                }
            } header: {
                Text("Adresa doplňku")
            } footer: {
                Text("Adresa může obsahovat tvůj přístupový token, proto je skrytá. Novou adresu doplněk před uložením ověří.")
            }

            if let message {
                Section { Text(message).font(.footnote).foregroundStyle(.red) }
            }
        }
        .navigationTitle(addon?.manifest.name ?? "Doplněk")
        .navigationBarTitleDisplayMode(.large)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            address = base + "/manifest.json"
            original = AddonConfigCoding.decode(base) ?? [:]
            for field in fields {
                values[field.key] = original[field.key].map(AddonConfigCoding.string) ?? field.defaultValue ?? ""
            }
        }
        .sheet(isPresented: $showingPage) {
            AddonConfigPage(url: URL(string: base + "/configure")) { url in await install(url) }
                .presentationBackground { GlassSheetBackground(url: ambient.url) }
        }
        // Doplněk se na stránce mohl přeinstalovat na novou adresu: tahle úprava už neplatí.
        .onChange(of: showingPage) { if !showingPage && !store.urls.contains(base) { dismiss() } }
    }

    /// Instalace z tlačítka na stránce nastavení (stránka zůstane otevřená).
    /// Adresa stejného druhu (hlavní / Webshare / Fastshare / Hellspy na stejném serveru)
    /// nahradí nainstalovaný doplněk, jinak se přidá nový. Vrací chybu, nebo nil.
    private func install(_ url: URL) async -> String? {
        do {
            let newBase = try AddonClient.baseURL(from: url.absoluteString)
            let kind = Self.kind(newBase)
            let host = URL(string: newBase)?.host()
            let sameHost = store.urls.filter { URL(string: $0)?.host() == host }
            // Doplňky s nastavením v adrese (Torrentio…): nová adresa nahradí doplněk se stejným id
            // na stejném serveru (nejdřív ten, jehož nastavení je otevřené), duplikáty zmizí.
            if !newBase.contains("/stremio/") {
                let (manifest, _) = try await AddonClient.manifest(base: newBase)
                let matches = store.installed.filter { URL(string: $0.base)?.host() == host && $0.manifest.id == manifest.id }
                if let target = matches.first(where: { $0.base == base }) ?? matches.first {
                    let installed = try await store.replace(target.base, with: newBase)
                    for duplicate in matches where duplicate.base != target.base && duplicate.base != installed {
                        store.remove(duplicate.base)
                    }
                } else {
                    try await store.add(newBase)
                }
                return nil
            }
            if let existing = sameHost.first(where: { Self.kind($0) == kind }) {
                try await store.replace(existing, with: newBase)
            } else if Self.isCombined(kind), let first = sameHost.first(where: { Self.isProvider(Self.kind($0)) }) {
                // Jeden doplněk se všemi službami nahradí samostatné Webshare / Fastshare / Hellspy.
                try await store.replace(first, with: newBase)
            } else {
                try await store.add(newBase)
            }
            if Self.isCombined(kind) {
                for old in store.urls where URL(string: old)?.host() == host && Self.isProvider(Self.kind(old)) {
                    store.remove(old)
                }
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Hlavní doplněk (všechny služby): „“ nebo „f“ (varianta pro Fusion).
    private static func isCombined(_ kind: String) -> Bool { kind.isEmpty || kind == "f" }
    /// Doplněk jedné služby: „p/webshare“, „f/p/hellspy“…
    private static func isProvider(_ kind: String) -> Bool { kind.hasPrefix("p/") || kind.hasPrefix("f/p/") }

    /// Část adresy za klíčem: `…/stremio/<klíč>/p/webshare` → „p/webshare“, hlavní doplněk → „“.
    private static func kind(_ base: String) -> String {
        let parts = (URL(string: base)?.path ?? "").split(separator: "/").map(String.init)
        guard let index = parts.firstIndex(of: "stremio"), index + 1 < parts.count else { return parts.joined(separator: "/") }
        return parts.dropFirst(index + 2).joined(separator: "/")
    }

    private var missingRequired: Bool {
        fields.contains { $0.required && (values[$0.key] ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
    }

    @ViewBuilder
    private func fieldRow(_ field: Manifest.ConfigField) -> some View {
        let title = (field.title ?? field.key) + (field.required ? " *" : "")
        let binding = Binding(get: { values[field.key] ?? "" }, set: { values[field.key] = $0 })
        switch field.type {
        case "checkbox":
            Toggle(title, isOn: Binding(get: { AddonConfigCoding.isOn(values[field.key]) },
                                        set: { values[field.key] = $0 ? "true" : "false" }))
        case "select":
            Picker(title, selection: binding) {
                if !field.required { Text("—").tag("") }
                ForEach(field.options, id: \.self) { Text($0).tag($0) }
            }
        case "password":
            LabeledContent(title) {
                SecureField(title, text: binding)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
        case "number":
            LabeledContent(title) {
                TextField(title, text: binding).keyboardType(.decimalPad).multilineTextAlignment(.trailing)
            }
        default:
            LabeledContent(title) {
                TextField(title, text: binding)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
        }
    }

    private func saveFields() async {
        var config = original
        for field in fields {
            let text = values[field.key] ?? ""
            switch field.type {
            case "checkbox":
                // Zachová tvar, jaký doplněk používal (true/false, nebo „checked“).
                let on = AddonConfigCoding.isOn(text)
                if original[field.key] is String {
                    if on { config[field.key] = "checked" } else { config.removeValue(forKey: field.key) }
                } else {
                    config[field.key] = on
                }
            case "number":
                if text.isEmpty {
                    config[field.key] = nil
                } else if let number = Double(text.replacingOccurrences(of: ",", with: ".")) {
                    if number == number.rounded(), abs(number) < 1e15 { config[field.key] = Int(number) } else { config[field.key] = number }
                } else {
                    config[field.key] = text
                }
            default:
                config[field.key] = text.isEmpty ? nil : text
            }
        }
        guard let newBase = AddonConfigCoding.encode(config, into: base) else {
            message = "Nastavení se nepodařilo zakódovat do adresy."
            return
        }
        await apply(newBase)
    }

    private func apply(_ input: String) async {
        saving = true
        defer { saving = false }
        do {
            try await store.replace(base, with: input)
            message = nil
            dismiss()
        } catch {
            message = "Novou adresu se nepodařilo načíst: \(error.localizedDescription)"
        }
    }
}

/// Nastavení zakódované v adrese podle Stremio SDK: `https://server/<JSON v URL kódování>/manifest.json`.
enum AddonConfigCoding {
    /// Poslední část cesty, pokud je to zakódovaný JSON objekt.
    static func decode(_ base: String) -> [String: Any]? {
        guard let url = URL(string: base) else { return nil }
        let last = url.path(percentEncoded: true).split(separator: "/").last.map(String.init) ?? ""
        for candidate in [last.removingPercentEncoding, Data(base64URL: last).flatMap { String(data: $0, encoding: .utf8) }] {
            if let text = candidate, let data = text.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return object
            }
        }
        return nil
    }

    /// Nahradí poslední část cesty novým nastavením (nebo ho přidá, když tam žádné nebylo).
    static func encode(_ config: [String: Any], into base: String) -> String? {
        guard var components = URLComponents(string: base),
              let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return nil }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        guard let encoded = json.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        var parts = components.percentEncodedPath.split(separator: "/").map(String.init)
        if decode(base) != nil, !parts.isEmpty { parts.removeLast() }
        parts.append(encoded)
        components.percentEncodedPath = "/" + parts.joined(separator: "/")
        return components.string
    }

    static func string(_ value: Any) -> String {
        if let text = value as? String { return text }
        if let number = value as? NSNumber {
            // JSON true/false je NSNumber typu CFBoolean; čísla 0 a 1 se za ně vydávat nemají.
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            return number.stringValue
        }
        return "\(value)"
    }

    static func isOn(_ value: String?) -> Bool {
        ["true", "checked", "on", "1", "yes"].contains((value ?? "").lowercased())
    }
}

private extension Data {
    init?(base64URL text: String) {
        var value = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while value.count % 4 != 0 { value += "=" }
        self.init(base64Encoded: value)
    }
}

/// Stránka nastavení addonu ve webovém zobrazení. Odkaz na instalaci (`stremio://…`
/// nebo adresa končící `manifest.json`) se nezobrazí, ale předá se aplikaci.
struct AddonConfigPage: View {
    let url: URL?
    /// Nainstaluje doplněk; vrací chybu, nebo nil. Stránka zůstává otevřená.
    let onInstall: (URL) async -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var loading = true
    @State private var banner: String?

    var body: some View {
        NavigationStack {
            Group {
                if let url {
                    ConfigWebView(url: url, loading: $loading, onInstall: onInstall) { banner = $0 }
                        .ignoresSafeArea(edges: .bottom)
                } else {
                    ContentUnavailableView("Stránka nastavení není k dispozici", systemImage: "slider.horizontal.3")
                }
            }
            .overlay { if loading { ProgressView() } }
            .overlay(alignment: .top) {
                if let banner {
                    Text(banner)
                        .font(.fuzeCardTitle)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .glassEffect()
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .task(id: banner) {
                            try? await Task.sleep(for: .seconds(3))
                            withAnimation { self.banner = nil }
                        }
                }
            }
            .containerBackground(.clear, for: .navigation)
            .navigationTitle("Nastavení doplňku")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Zavřít", systemImage: "xmark") { dismiss() } }
            }
        }
    }

    /// Adresa manifestu z odkazu na instalaci, nebo nil.
    static func installURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else { return nil }
        if url.scheme?.lowercased() == "stremio" {
            return URL(string: "https://" + trimmed.dropFirst("stremio://".count))
        }
        guard ["http", "https"].contains(url.scheme?.lowercased()), url.path.hasSuffix("manifest.json") else { return nil }
        return url
    }
}

private struct ConfigWebView: UIViewRepresentable {
    let url: URL
    @Binding var loading: Bool
    let onInstall: (URL) async -> String?
    /// Krátká zpráva nad stránkou (instalace zachycená z odkazu, ne z tlačítka).
    let notify: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Nastavení se nemá míchat s jinými weby ani zůstávat v Safari.
        config.websiteDataStore = .nonPersistent()
        // Vzhled stránky addonu sladěný s aplikací (iOS formulář, průsvitné pozadí).
        config.userContentController.addUserScript(WKUserScript(source: Self.styleScript,
                                                                injectionTime: .atDocumentEnd,
                                                                forMainFrameOnly: true))
        // „Kopírovat“ u adres doplňku → „Instalovat“ (nainstaluje se rovnou, stránka zůstane).
        config.userContentController.addUserScript(WKUserScript(source: Self.installScript,
                                                                injectionTime: .atDocumentEnd,
                                                                forMainFrameOnly: true))
        config.userContentController.add(context.coordinator, name: "fuzeInstall")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.isOpaque = false
        view.backgroundColor = .clear
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "fuzeInstall")
    }

    /// Tlačítka kopírující adresu manifestu a odkaz „Instalovat do Stremia“ pošlou adresu aplikaci.
    /// Aplikace po instalaci zavolá `fuzeInstalled(id, chyba)` a tlačítko ukáže výsledek.
    private static let installScript = """
    (function(){
      var next = 0;
      function hook(el, url, label){
        if (el.dataset.fuze) return;
        el.dataset.fuze = String(++next);
        el.removeAttribute('onclick');
        el.textContent = label;
        el.addEventListener('click', function(e){
          e.preventDefault(); e.stopPropagation();
          el.textContent = 'Instaluji…';
          window.webkit.messageHandlers.fuzeInstall.postMessage({id: el.dataset.fuze, url: url});
        }, true);
      }
      function convert(){
        document.querySelectorAll('button, .btn').forEach(function(b){
          var m = (b.getAttribute('onclick') || '').match(/writeText\\('([^']+)'\\)/);
          if (m && /manifest\\.json$/.test(m[1])) hook(b, m[1], 'Instalovat');
        });
        document.querySelectorAll('a[href^="stremio://"]').forEach(function(a){
          hook(a, 'https://' + a.getAttribute('href').slice('stremio://'.length), 'Instalovat');
        });
      }
      window.fuzeInstalled = function(id, error){
        var el = document.querySelector('[data-fuze="' + id + '"]');
        if (!el) return;
        el.textContent = error ? ('Chyba: ' + error) : 'Nainstalováno ✓';
      };
      convert();
      new MutationObserver(convert).observe(document.documentElement, {childList: true, subtree: true});
    })();
    """

    /// Styl ve vzhledu iOS: skupiny polí jako karty, nadpisy sekcí nad nimi, zaoblená pole
    /// a bílé tlačítko jako v aplikaci. Platí pro běžné formuláře na stránkách addonů.
    private static let css = """
    :root { color-scheme: dark; }
    html, body { background: transparent !important; color: #fff !important;
      font-family: -apple-system, system-ui, sans-serif !important; -webkit-text-size-adjust: 100%; }
    body { margin: 0 !important; padding: 4px 16px 40px !important; max-width: none !important; }
    body > *, main, .container, .wrap, .card, form { background: transparent !important; box-shadow: none !important;
      border: none !important; max-width: none !important; }
    h1 { font-size: 28px !important; font-weight: 700 !important; margin: 8px 4px 6px !important; letter-spacing: .2px; }
    h2, h3 { font-size: 20px !important; font-weight: 600 !important; margin: 18px 4px 6px !important; }
    p, small, .hint, .note, .muted { color: rgba(235,235,245,.6) !important; font-size: 15px !important;
      line-height: 1.35 !important; margin: 4px 4px 10px !important; }
    fieldset { position: relative; border: none !important; border-radius: 22px !important;
      background: rgba(118,118,128,.18) !important; padding: 4px 16px 14px !important; margin: 52px 0 8px !important;
      min-width: 0; box-shadow: inset 0 0 0 1px rgba(255,255,255,.08) !important; }
    legend { position: absolute; top: -38px; left: 4px; right: 4px; padding: 0 !important;
      font-size: 22px !important; font-weight: 700 !important; letter-spacing: .2px;
      color: #fff !important; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
    fieldset > .hint:first-of-type { margin: 12px 2px 0 !important; font-size: 13px !important; }
    label { display: block; font-size: 13px !important; font-weight: 500 !important;
      color: rgba(235,235,245,.6) !important; margin: 12px 2px 6px !important; }
    input:not([type=checkbox]):not([type=radio]):not([type=submit]):not([type=button]), select, textarea {
      width: 100% !important; box-sizing: border-box !important; -webkit-appearance: none; appearance: none;
      background: rgba(118,118,128,.24) !important; color: #fff !important; border: none !important;
      border-radius: 12px !important; font: 17px -apple-system, system-ui !important; padding: 12px 14px !important;
      outline: none !important; box-shadow: none !important; }
    input:focus, select:focus, textarea:focus { box-shadow: 0 0 0 2px rgba(255,255,255,.35) !important; }
    input::placeholder { color: rgba(235,235,245,.3); }
    input[type=checkbox], input[type=radio] { accent-color: #34c759; width: 22px; height: 22px; vertical-align: middle; }
    button, input[type=submit], input[type=button], .btn, a.button {
      display: block; width: 100% !important; box-sizing: border-box; -webkit-appearance: none; appearance: none;
      border: none !important; border-radius: 999px !important; background: rgba(255,255,255,.92) !important;
      color: #000 !important; font: 600 17px -apple-system, system-ui !important; padding: 15px 18px !important;
      margin: 22px 0 8px !important; text-align: center; text-decoration: none !important; }
    button:active, input[type=submit]:active { opacity: .7; }
    a { color: #7cb7ff; }
    hr { border: none; height: 1px; background: rgba(255,255,255,.12); }
    """

    /// Stránky s vlastním vzhledem (Torrentio…) dostanou jen průhledné pozadí a tmavý režim;
    /// celý styl iOS jen jednoduché formuláře (Stream Cinema, fieldset + legend).
    private static let lightCSS = """
    :root { color-scheme: dark; }
    html, body { background: transparent !important; -webkit-text-size-adjust: 100%; }
    """

    private static var styleScript: String {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "`", with: "\\`")
        }
        return """
        (function(){
          var full = location.pathname.indexOf('/stremio/') >= 0 || !!document.querySelector('fieldset legend');
          var s = document.createElement('style');
          s.textContent = full ? `\(escape(css))` : `\(escape(lightCSS))`;
          document.head.appendChild(s);
        })();
        """
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        let parent: ConfigWebView

        init(_ parent: ConfigWebView) { self.parent = parent }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let id = body["id"] as? String,
                  let text = body["url"] as? String, let url = AddonConfigPage.installURL(text) else { return }
            let webView = message.webView
            Task {
                let error = await guardedInstall(url, from: webView)
                let escaped = (error ?? "").replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
                // Bez čekání na výsledek: asynchronní varianta padá, když skript vrátí undefined.
                webView?.evaluateJavaScript("window.fuzeInstalled('\(id)', \(error == nil ? "null" : "'\(escaped)'"))",
                                            completionHandler: nil)
            }
        }

        /// Instalace bez dotazu jen pro doplněk na stejném serveru jako stránka nastavení.
        /// Jiný server (stránka může odkázat kamkoli, i bez kliknutí) potvrdí uživatel –
        /// cizí doplněk by jinak mohl nahradit nainstalovaný nebo se tvářit jako Stream Cinema.
        private func guardedInstall(_ url: URL, from webView: WKWebView?) async -> String? {
            let pageHost = parent.url.host()?.lowercased()
            let host = url.host()?.lowercased()
            if let host, host == pageHost { return await parent.onInstall(url) }
            guard await confirm(host: host ?? url.absoluteString, from: webView) else {
                return "Instalace zrušena"
            }
            return await parent.onInstall(url)
        }

        private func confirm(host: String, from webView: WKWebView?) async -> Bool {
            guard var top = webView?.window?.rootViewController else { return false }
            while let presented = top.presentedViewController { top = presented }
            let presenter = top
            return await withCheckedContinuation { continuation in
                let alert = UIAlertController(
                    title: "Instalovat doplněk z jiného serveru?",
                    message: "Stránka nastavení chce nainstalovat doplněk ze serveru \(host). Pokračuj, jen pokud mu věříš.",
                    preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "Zrušit", style: .cancel) { _ in continuation.resume(returning: false) })
                alert.addAction(UIAlertAction(title: "Instalovat", style: .default) { _ in continuation.resume(returning: true) })
                presenter.present(alert, animated: true)
            }
        }

        /// Instalace zachycená z odkazu (ne z tlačítka): výsledek jako zpráva nad stránkou.
        private func installFromLink(_ url: URL, from webView: WKWebView?) {
            Task {
                let error = await guardedInstall(url, from: webView)
                parent.notify(error.map { "Chyba: \($0)" } ?? "Doplněk nainstalován")
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let target = action.request.url, let install = AddonConfigPage.installURL(target.absoluteString) else {
                return .allow
            }
            installFromLink(install, from: webView)
            return .cancel
        }

        /// Odkaz do nového okna (target=_blank) se otevře ve stejném zobrazení.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let target = action.request.url {
                if let install = AddonConfigPage.installURL(target.absoluteString) {
                    installFromLink(install, from: webView)
                } else {
                    webView.load(action.request)
                }
            }
            return nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { parent.loading = false }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { parent.loading = false }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.loading = false
        }
    }
}
