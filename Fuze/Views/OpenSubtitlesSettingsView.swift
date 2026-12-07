import SwiftUI

/// OpenSubtitles: API klíč, volitelný účet, jazyk a automatický výběr titulků.
struct OpenSubtitlesSettingsView: View {
    typealias S = OpenSubtitlesSettings
    @AppStorage(S.autoKey) private var auto = false
    @AppStorage(S.languageKey) private var language = ""
    @AppStorage(S.fallbackKey) private var fallback = false
    @AppStorage(S.hashKey) private var hash = true
    @AppStorage(S.userKey) private var username = ""

    @State private var keyInput = ""
    @State private var passwordInput = ""
    @State private var connected = S.isConfigured
    @State private var hasPassword = S.password != nil
    @State private var loading = false
    @State private var message: String?
    @State private var remaining: Int?
    @State private var cleared = false

    private var model: OfflineModelStore { .shared }

    var body: some View {
        Form {
            Section {
                if connected {
                    LabeledContent("API klíč", value: "Uložený")
                    Button("Odebrat klíč", role: .destructive) {
                        S.apiKey = nil
                        connected = false
                        message = nil
                    }
                } else {
                    SecureField("API klíč OpenSubtitles", text: $keyInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            } header: {
                Text("API klíč")
            } footer: {
                Text("Klíč si vytvoříš zdarma na opensubtitles.com v části API Consumers. Uloží se do Keychainu.")
            }

            Section {
                TextField("Uživatelské jméno (nepovinné)", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField(hasPassword ? "Heslo uložené" : "Heslo", text: $passwordInput)
                if let remaining {
                    LabeledContent("Zbývá stažení dnes", value: "\(remaining)")
                }
                Button(loading ? "Ověřuji…" : "Ověřit a uložit") { Task { await save() } }
                    .disabled(loading || (!connected && keyInput.trimmingCharacters(in: .whitespaces).isEmpty))
                if let message { Text(message).font(.caption).foregroundStyle(.red) }
            } header: {
                Text("Účet")
            } footer: {
                Text("Bez účtu dovolí OpenSubtitles jen pár stažení denně z jedné IP adresy, s bezplatným účtem 20 denně. Hledání se do limitu nepočítá, jen stažení. Stažené titulky se ukládají, takže se při dalším přehrání stejného videa znovu nestahují.")
            }

            Section {
                Toggle("Hledat titulky automaticky", isOn: $auto)
                    .disabled(!connected)
                NavigationLink {
                    ChoiceList(title: "Jazyk titulků",
                               options: [("", "Podle preferovaných titulků")]
                                   + PlaybackPreferences.languages.map { ($0.code, $0.name) },
                               selection: $language)
                } label: {
                    LabeledContent("Jazyk", value: PlaybackPreferences.language(language)?.name
                                   ?? "Podle preferovaných (\(PlaybackPreferences.language(S.language)?.name ?? S.language))")
                }
                Toggle("Přesná shoda se souborem", isOn: $hash)
            } header: {
                Text("Vyhledávání")
            } footer: {
                Text("Po spuštění videa se titulky vyhledají podle IMDb ID (u seriálů řada a díl). Nejdřív se zkusí titulky přesně k tomuto souboru: aplikace spočítá jeho otisk ze dvou úseků po 64 KB ze začátku a konce, nic dalšího nestahuje. Pak rozhoduje název vydání a nakonec se ověří, že poslední titulek končí těsně před koncem videa, aby titulky seděly i časově. Když už má video titulky ve zvoleném jazyce, nic se nehledá. Ručně vybrat najdeš v přehrávači v nabídce titulků → OpenSubtitles.")
            }

            Section {
                Toggle("Chybějící přeložit z angličtiny", isOn: $fallback)
                    .disabled(!connected || !auto)
                if !model.isInstalled {
                    NavigationLink("Stáhnout offline model") { SubtitleLanguageSettingsView() }
                } else if let variant = model.installedVariant, !variant.languages.contains(S.language) {
                    Text("Stažený offline model neumí \(PlaybackPreferences.language(S.language)?.name ?? S.language).")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("Překlad")
            } footer: {
                Text("Když titulky ve zvoleném jazyce chybí nebo žádné nesedí na délku videa, použijí se anglické (z videa, nebo z OpenSubtitles) a přeloží je offline model přímo v telefonu. Potřebuje stažený offline model (Titulky → Jazyk a překlad titulků → Překladač → Offline model). Pokud máš zapnutý překlad titulků v Nastavení, použije se jeho překladač.")
            }

            Section {
                Link("Vytvořit klíč na opensubtitles.com", destination: URL(string: "https://www.opensubtitles.com/consumers")!)
                    .foregroundStyle(.primary)
                Button(cleared ? "Stažené titulky smazány" : "Smazat stažené titulky", role: .destructive) {
                    OpenSubtitles.clearCache()
                    cleared = true
                }
                .disabled(cleared)
            }
        }
        .navigationTitle("OpenSubtitles")
    }

    private func save() async {
        loading = true
        defer { loading = false }
        let key = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let previousKey = S.apiKey
        if !key.isEmpty { S.apiKey = key }
        if !passwordInput.isEmpty { S.password = passwordInput }
        if username.isEmpty { S.password = nil }
        do {
            remaining = try await OpenSubtitles.shared.verify()
            keyInput = ""
            passwordInput = ""
            connected = true
            hasPassword = S.password != nil
            message = nil
        } catch {
            // Neplatný nový klíč se neuloží.
            if !key.isEmpty { S.apiKey = previousKey }
            connected = S.isConfigured
            message = error.localizedDescription
        }
    }
}

/// Vlastní Webshare účet: Fuze si odkaz na video vyžádá z telefonu (odkaz je vázaný na IP adresu).
struct WebshareSettingsView: View {
    @State private var username = WebshareAccount.username ?? ""
    @State private var password = ""
    @State private var connected = WebshareAccount.isConfigured
    @State private var vipUntil: String?
    @State private var loading = false
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                if connected {
                    LabeledContent("Účet", value: WebshareAccount.username ?? "")
                    LabeledContent("VIP do", value: vipUntil ?? (loading ? "…" : "—"))
                    Button("Odhlásit", role: .destructive) {
                        WebshareAccount.logout()
                        connected = false
                        vipUntil = nil
                    }
                } else {
                    TextField("Jméno nebo e-mail", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textContentType(.username)
                    SecureField("Heslo", text: $password)
                        .textContentType(.password)
                    Button(loading ? "Přihlašuji…" : "Přihlásit") { Task { await login() } }
                        .disabled(loading || username.isEmpty || password.isEmpty)
                }
                if let message { Text(message).font(.caption).foregroundStyle(.red) }
            } footer: {
                Text("Webshare vydává odkaz na video jen pro IP adresu, ze které si o něj někdo řekl. Fuze si ho proto vyžádá přímo z telefonu přes tvůj účet, stejně jako iOS-SCC. Platí pro streamy z doplňku Stream Cinema. Heslo je v Keychainu a když přihlášení propadne, Fuze se přihlásí znovu sama.")
            }
        }
        .navigationTitle("Webshare")
        .task { await refresh() }
    }

    private func login() async {
        loading = true
        defer { loading = false }
        do {
            try await WebshareAccount.login(username: username.trimmingCharacters(in: .whitespaces), password: password)
            password = ""
            message = nil
            connected = true
            await refresh()
        } catch {
            message = error.localizedDescription
        }
    }

    private func refresh() async {
        guard connected else { return }
        loading = true
        vipUntil = await WebshareAccount.vipUntil()
        loading = false
    }
}
