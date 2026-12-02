import SwiftUI

struct SettingsView: View {
    @Environment(TMDBSettings.self) private var tmdb
    @Environment(TraktService.self) private var trakt
    @AppStorage(MPVPlayer.hdrKey) private var hdr = true
    @AppStorage(MPVCore.bufferKey) private var bufferMB = 96
    @State private var input = ""
    @State private var message: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink { AddonsView() } label: { Label("Addony", systemImage: "puzzlepiece.extension") }
                    NavigationLink { WebDAVView() } label: {
                        Label("Servery WebDAV", systemImage: "externaldrive.connected.to.line.below")
                    }
                    NavigationLink { ImageCacheSettingsView() } label: {
                        Label("Mezipaměť obrázků", systemImage: "photo.stack")
                    }
                    NavigationLink { TraktSettingsView() } label: {
                        LabeledContent {
                            Text(trakt.isConnected ? (trakt.username ?? "Připojeno") : "Nepřipojeno")
                        } label: {
                            Label("Trakt", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                }
                Section {
                    Toggle(isOn: $hdr) { Label("HDR passthrough", systemImage: "sun.max") }
                    Picker(selection: $bufferMB) {
                        ForEach(MPVCore.bufferOptions, id: \.self) { mb in
                            Text(mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB").tag(mb)
                        }
                    } label: {
                        Label("Vyrovnávací paměť", systemImage: "memorychip")
                    }
                    LabeledContent("Obraz v obraze",
                                   value: PiPController.isSupported ? "Tlačítko v přehrávači" : "Nepodporováno")
                } header: {
                    Text("Přehrávač")
                } footer: {
                    Text(UIScreen.main.potentialEDRHeadroom > 1
                         ? "HDR10 a HLG se pošlou na displej v plném rozsahu jasu. Po vypnutí se HDR převede do SDR. Vyrovnávací paměť se plní dopředu i během pauzy, třetina zůstává pro skok zpátky a přepnutí do obrazu v obraze. Změny platí od dalšího spuštění videa."
                         : "Tento displej HDR neumí, HDR video se převede do SDR.")
                }
                Section {
                    if tmdb.credential.isEmpty {
                        SecureField("API klíč nebo přístupový token", text: $input)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button(busy ? "Ověřuji…" : "Ověřit a uložit") { Task { await save() } }
                            .disabled(busy || input.isEmpty)
                    } else {
                        Label("Připojeno", systemImage: "checkmark.circle.fill")
                        Button("Odebrat klíč", role: .destructive) {
                            tmdb.remove()
                            message = nil
                        }
                    }
                    if let message { Text(message).font(.caption).foregroundStyle(.red) }
                } header: {
                    Text("TMDB metadata")
                } footer: {
                    Text("Klíč získáš zdarma na themoviedb.org v nastavení účtu v sekci API. Doplní popisy, obrázky, obsazení a názvy dílů.\n\nThis product uses the TMDB API but is not endorsed or certified by TMDB.")
                }
                Section {
                    LabeledContent("Verze", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                }
            }
            .navigationTitle("Nastavení")
        }
    }

    private func save() async {
        busy = true
        defer { busy = false }
        do {
            let stored = try await tmdb.save(input)
            input = ""
            message = stored ? nil : "Klíč funguje, ale nepodařilo se ho uložit. Po restartu ho zadej znovu."
        } catch {
            message = error.localizedDescription
        }
    }
}

/// Nastavení kvality a mezipaměti obrázků.
struct ImageCacheSettingsView: View {
    @AppStorage(ImageCache.qualityKey) private var quality = ImageQuality.balanced.rawValue
    @AppStorage(ImageCache.sizeKey) private var sizeMB = 200
    @AppStorage(ImageCache.daysKey) private var days = 3
    @State private var usage: Int?

    var body: some View {
        Form {
            Section {
                NavigationLink {
                    ChoiceList(title: "Kvalita obrázků", options: ImageQuality.allCases.map { ($0.rawValue, $0.name) },
                               selection: $quality)
                } label: {
                    LabeledContent("Kvalita obrázků", value: ImageQuality(rawValue: quality)?.name ?? "")
                }
            } footer: {
                Text("Vyvážená volí vhodnou velikost pro tento displej a od vysoké se většinou nedá rozeznat. Úspora dat stahuje ještě menší obrázky.")
            }
            Section {
                NavigationLink {
                    ChoiceList(title: "Velikost na disku", options: [100, 200, 500, 1024].map { ($0, Self.size($0)) },
                               selection: $sizeMB)
                } label: {
                    LabeledContent("Velikost na disku", value: Self.size(sizeMB))
                }
            } footer: {
                Text("Kolik místa smí zabrat uložené plakáty a pozadí. Po dosažení limitu se nejstarší obrázky smažou automaticky.")
            }
            Section {
                NavigationLink {
                    ChoiceList(title: "Uchovat obrázky", options: [1, 3, 7, 30].map { ($0, Self.days($0)) },
                               selection: $days)
                } label: {
                    LabeledContent("Uchovat obrázky", value: Self.days(days))
                }
            } footer: {
                Text("Jak dlouho zůstanou obrázky uložené, než se stáhnou znovu. Delší doba zrychlí aplikaci na pomalém připojení, kratší dřív ukáže změněné obrázky.")
            }
            Section {
                LabeledContent("Využito") {
                    if let usage {
                        Text(Int64(usage), format: .byteCount(style: .file))
                    } else {
                        ProgressView()
                    }
                }
                Button("Vymazat mezipaměť obrázků", role: .destructive) {
                    Task.detached {
                        ImageCache.shared.clear()
                        await refresh()
                    }
                }
            } footer: {
                Text("Po vymazání se obrázky podle potřeby stáhnou znovu.")
            }
        }
        .navigationTitle("Mezipaměť obrázků")
        .task { await refresh() }
        .onChange(of: sizeMB) { Task.detached { ImageCache.shared.trim(); await refresh() } }
        .onChange(of: days) { Task.detached { ImageCache.shared.trim(); await refresh() } }
    }

    private func refresh() async {
        let bytes = await Task.detached(priority: .utility) { ImageCache.shared.diskUsage() }.value
        await MainActor.run { usage = bytes }
    }

    private static func size(_ mb: Int) -> String { mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB" }

    private static func days(_ count: Int) -> String {
        switch count {
        case 1: "1 den"
        case 2...4: "\(count) dny"
        default: "\(count) dní"
        }
    }
}

/// Seznam voleb s fajfkou u vybrané.
private struct ChoiceList<Value: Hashable>: View {
    let title: String
    let options: [(Value, String)]
    @Binding var selection: Value
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            ForEach(options, id: \.0) { option in
                Button {
                    selection = option.0
                    dismiss()
                } label: {
                    HStack {
                        Text(option.1).foregroundStyle(.primary)
                        Spacer()
                        if selection == option.0 { Image(systemName: "checkmark").fontWeight(.semibold) }
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Připojení účtu Trakt a synchronizace.
struct TraktSettingsView: View {
    @Environment(TraktService.self) private var trakt
    @Environment(WatchStore.self) private var watch
    @Environment(AddonStore.self) private var store
    @Environment(\.openURL) private var openURL
    @State private var clientID = ""
    @State private var clientSecret = ""
    @State private var code: TraktService.DeviceCode?
    @State private var waiting: Task<Void, Never>?
    @State private var message: String?

    var body: some View {
        Form {
            if trakt.client == nil {
                Section {
                    TextField("Client ID", text: $clientID)
                    SecureField("Client Secret", text: $clientSecret)
                    Button("Uložit") {
                        message = trakt.saveClient(id: clientID, secret: clientSecret)
                            ? nil : "Klíče se nepodařilo uložit."
                        clientSecret = ""
                    }
                    .disabled(clientID.isEmpty || clientSecret.isEmpty)
                } header: {
                    Text("Aplikace Trakt")
                } footer: {
                    Text("Na trakt.tv/oauth/applications vytvoř novou aplikaci, jako Redirect URI zadej urn:ietf:wg:oauth:2.0:oob a sem zkopíruj Client ID a Client Secret. Uloží se do Keychainu.")
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            } else if !trakt.isConnected {
                Section {
                    if let code {
                        VStack(spacing: 10) {
                            Text("Na stránce zadej kód").font(.subheadline).foregroundStyle(.secondary)
                            Text(code.userCode)
                                .font(.system(size: 34, weight: .bold, design: .monospaced))
                                .textSelection(.enabled)
                            ProgressView().padding(.top, 4)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        Button("Otevřít \(code.verificationURL)", systemImage: "safari") {
                            UIPasteboard.general.string = code.userCode
                            if let url = URL(string: code.verificationURL) { openURL(url) }
                        }
                        Button("Zrušit", role: .cancel) { cancel() }
                    } else {
                        Button("Připojit účet Trakt", systemImage: "person.badge.key") { connect() }
                    }
                } footer: {
                    Text("Kód se při otevření stránky zkopíruje do schránky. Po potvrzení se účet připojí sám.")
                }
                if !trakt.usesBuiltInClient {
                    Section {
                        Button("Změnit klíče aplikace", role: .destructive) { trakt.removeClient() }
                    }
                }
            } else {
                Section {
                    LabeledContent("Účet", value: trakt.username ?? "Připojeno")
                    LabeledContent("Poslední synchronizace") {
                        if trakt.syncing {
                            ProgressView()
                        } else {
                            Text(trakt.lastSync.map { $0.formatted(.relative(presentation: .named)) } ?? "Zatím ne")
                        }
                    }
                    Button("Synchronizovat teď", systemImage: "arrow.triangle.2.circlepath") {
                        Task { await trakt.sync(watch: watch, store: store, force: true) }
                    }
                    .disabled(trakt.syncing)
                    if let error = trakt.syncError {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                } footer: {
                    Text("Přehrávání se průběžně odesílá (scrobble), od 80 % se titul na Traktu označí jako zhlédnutý. Zhlédnuté filmy a díly i rozkoukané tituly se stahují při spuštění aplikace. Rozkoukané z Traktu zapneš v nabídce sekce Pokračovat ve sledování.")
                }
                Section {
                    Button("Odpojit Trakt", role: .destructive) {
                        Task {
                            await trakt.disconnect()
                            watch.setRemote(watched: [], entries: [])
                        }
                    }
                }
            }
            if let message {
                Section { Text(message).font(.caption).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Trakt")
        .onDisappear { cancel() }
    }

    private func connect() {
        message = nil
        waiting = Task {
            do {
                let received = try await trakt.requestCode()
                code = received
                try await trakt.waitForApproval(received)
                code = nil
                await trakt.sync(watch: watch, store: store, force: true)
            } catch is CancellationError {
                code = nil
            } catch {
                code = nil
                message = error.localizedDescription
            }
        }
    }

    private func cancel() {
        waiting?.cancel()
        waiting = nil
        code = nil
    }
}
