import SwiftUI

/// Řádek hlavního nastavení: ikona a název jako ve Fusion.
private struct SettingsRow: View {
    let title: String
    let symbol: String
    var value: String?

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .regular))
                .frame(width: 28)
            Text(title)
            Spacer()
            if let value { Text(value).foregroundStyle(.secondary) }
        }
        .padding(.vertical, 6)
    }
}

struct SettingsView: View {
    @Environment(Ambient.self) private var ambient
    @Environment(AddonStore.self) private var store
    @State private var editingWidgets = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink { ICloudSyncView() } label: { SettingsRow(title: "iCloud", symbol: "icloud") }
                    NavigationLink { AccountsView() } label: {
                        SettingsRow(title: "Účty", symbol: "person.crop.circle")
                    }
                    NavigationLink { MetadataSettingsView() } label: {
                        SettingsRow(title: "Metadata", symbol: "doc.text.magnifyingglass")
                    }
                    Button { editingWidgets = true } label: {
                        HStack {
                            SettingsRow(title: "Widgety", symbol: "square.grid.2x2")
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .foregroundStyle(.primary)
                    NavigationLink { AddonsView() } label: {
                        SettingsRow(title: "Doplňky", symbol: "puzzlepiece.extension")
                    }
                    NavigationLink { ProgressSettingsView() } label: {
                        SettingsRow(title: "Průběh", symbol: "chart.bar")
                    }
                    NavigationLink { PlayerSettingsView() } label: {
                        SettingsRow(title: "Přehrávač", symbol: "play.circle")
                    }
                    NavigationLink { ImageCacheSettingsView() } label: {
                        SettingsRow(title: "Obrázky", symbol: "photo.on.rectangle")
                    }
                    NavigationLink { WebDAVView() } label: {
                        SettingsRow(title: "Servery WebDAV", symbol: "externaldrive.connected.to.line.below")
                    }
                } footer: {
                    Text("Fuze \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                        .frame(maxWidth: .infinity)
                        .padding(.top, 8)
                }
            }
            .navigationTitle("Nastavení")
            .fullScreenCover(isPresented: $editingWidgets) {
                WidgetEditorView()
                    .presentationBackground { GlassSheetBackground(url: ambient.url) }
            }
        }
    }
}

/// iCloud: synchronizace mezi zařízeními se stejným Apple ID.
struct ICloudSyncView: View {
    @State private var enabled = CloudSync.isEnabled
    @State private var refresh = 0

    var body: some View {
        Form {
            Section {
                Toggle("Synchronizovat mezi zařízeními", isOn: $enabled)
                    .onChange(of: enabled) {
                        CloudSync.setEnabled(enabled)
                        refresh += 1
                    }
            } footer: {
                Text("Po zapnutí se nastavení, domovská obrazovka a rozkoukané tituly synchronizují mezi všemi zařízeními se stejným Apple ID. Změny z jiného zařízení se projeví po dalším spuštění. Addony a přihlášení se kvůli tokenům nesynchronizují.")
            }
            Section("Aktuální data") {
                LabeledContent {
                    Text("\(CloudSync.localCount) položek")
                } label: {
                    Label("Toto zařízení", systemImage: "iphone")
                }
                LabeledContent {
                    Text(CloudSync.remoteCount.map { "\($0) položek" } ?? "–")
                } label: {
                    Label("iCloud", systemImage: "icloud.fill")
                }
                if let last = CloudSync.lastSync {
                    LabeledContent("Poslední synchronizace", value: last.formatted(.relative(presentation: .named)))
                }
            }
            .id(refresh)
            if !CloudSync.isAvailable {
                Section {
                    Text("iCloud není dostupný. Zkontroluj přihlášení k iCloudu. U aplikace instalované mimo App Store musí podpis obsahovat oprávnění iCloud, jinak se data neuloží.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("iCloud")
    }
}

/// Připojené účty a služby.
struct AccountsView: View {
    @Environment(TraktService.self) private var trakt
    @Environment(TMDBSettings.self) private var tmdb

    var body: some View {
        Form {
            Section {
                NavigationLink { TraktSettingsView() } label: {
                    LabeledContent("Trakt", value: trakt.isConnected ? (trakt.username ?? "Připojeno") : "Nepřipojeno")
                }
                NavigationLink { MetadataSettingsView() } label: {
                    LabeledContent("TMDB", value: tmdb.credential.isEmpty ? "Nepřipojeno" : "Připojeno")
                }
            } footer: {
                Text("Správa připojených účtů a API služeb.")
            }
        }
        .navigationTitle("Účty")
    }
}

/// Metadata z TMDB: popisy, obrázky, obsazení a názvy dílů.
struct MetadataSettingsView: View {
    @Environment(TMDBSettings.self) private var tmdb
    @State private var input = ""
    @State private var message: String?
    @State private var busy = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Stav", value: tmdb.credential.isEmpty ? "Nepřipojeno" : "Připojeno")
                if tmdb.credential.isEmpty {
                    SecureField("API klíč nebo přístupový token", text: $input)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(busy ? "Ověřuji…" : "Ověřit a uložit") { Task { await save() } }
                        .disabled(busy || input.isEmpty)
                } else {
                    Button("Odebrat klíč", role: .destructive) {
                        tmdb.remove()
                        message = nil
                    }
                }
                if let message { Text(message).font(.caption).foregroundStyle(.red) }
            } header: {
                Text("TMDB")
            } footer: {
                Text("Klíč získáš zdarma na themoviedb.org v nastavení účtu v sekci API. Doplní popisy, obrázky, obsazení a názvy dílů. Ukládá se do Keychainu.")
            }
            Section {
                Link("Navštívit themoviedb.org", destination: URL(string: "https://www.themoviedb.org/settings/api")!)
                    .foregroundStyle(.primary)
            } footer: {
                Text("This product uses the TMDB API but is not endorsed or certified by TMDB.")
            }
        }
        .navigationTitle("Metadata")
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

/// Rozkoukané a zhlédnuté.
struct ProgressSettingsView: View {
    @Environment(WatchStore.self) private var watch
    @Environment(AddonStore.self) private var store
    @Environment(TraktService.self) private var trakt
    @AppStorage(ContinueSource.key) private var source = ContinueSource.local.rawValue
    @State private var confirmClear = false

    var body: some View {
        Form {
            Section {
                Picker("Pokračovat ve sledování", selection: $source) {
                    Text("Lokálně").tag(ContinueSource.local.rawValue)
                    Text("Z Traktu").tag(ContinueSource.trakt.rawValue)
                }
                .disabled(!trakt.isConnected && source == ContinueSource.local.rawValue)
                if trakt.isConnected {
                    Button("Synchronizovat s Traktem", systemImage: "arrow.triangle.2.circlepath") {
                        Task { await trakt.sync(watch: watch, store: store, force: true) }
                    }
                    .disabled(trakt.syncing)
                }
            } footer: {
                Text(trakt.isConnected
                     ? "Odkud se berou rozkoukané tituly na domovské obrazovce."
                     : "Rozkoukané z Traktu jdou zapnout po připojení účtu v Účty → Trakt.")
            }
            Section {
                LabeledContent("Rozkoukané", value: "\(watch.entries.count)")
                LabeledContent("Zhlédnuté", value: "\(watch.watched.count)")
                Button("Vymazat místní historii", role: .destructive) { confirmClear = true }
                    .disabled(watch.entries.isEmpty)
            } footer: {
                Text("Pozice se ukládá každých pár sekund. Od 90 % se titul označí jako zhlédnutý.")
            }
        }
        .navigationTitle("Průběh")
        .confirmationDialog("Vymazat rozkoukané tituly v tomto zařízení?", isPresented: $confirmClear,
                            titleVisibility: .visible) {
            Button("Vymazat", role: .destructive) { watch.removeAll() }
        }
    }
}

/// Přehrávač: HDR, vyrovnávací paměť, obraz v obraze.
struct PlayerSettingsView: View {
    @AppStorage(MPVPlayer.hdrKey) private var hdr = true
    @AppStorage(MPVCore.bufferKey) private var bufferMB = 96

    var body: some View {
        Form {
            Section {
                Toggle("HDR passthrough", isOn: $hdr)
            } footer: {
                Text(UIScreen.main.potentialEDRHeadroom > 1
                     ? "HDR10 a HLG se pošlou na displej v plném rozsahu jasu. Po vypnutí se HDR převede do SDR."
                     : "Tento displej HDR neumí, HDR video se převede do SDR.")
            }
            Section {
                NavigationLink {
                    ChoiceList(title: "Vyrovnávací paměť",
                               options: MPVCore.bufferOptions.map { ($0, Self.size($0)) },
                               selection: $bufferMB)
                } label: {
                    LabeledContent("Vyrovnávací paměť", value: Self.size(bufferMB))
                }
            } footer: {
                Text("Načítá se dopředu i během pauzy, dokud se paměť nezaplní. Třetina zůstává pro skok zpátky a rychlé přepnutí do obrazu v obraze. Změna platí od dalšího spuštění videa.")
            }
            Section {
                LabeledContent("Obraz v obraze",
                               value: PiPController.isSupported ? "Tlačítko v přehrávači" : "Nepodporováno")
            }
        }
        .navigationTitle("Přehrávač")
    }

    private static func size(_ mb: Int) -> String { mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB" }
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
struct ChoiceList<Value: Hashable>: View {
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
                    LabeledContent("Stav", value: "Nepřipojeno")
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
                        Button("Připojit k Traktu") { connect() }
                    }
                } footer: {
                    Text("Připoj účet Trakt pro Pokračovat ve sledování z Traktu a scrobbling. Kód se při otevření stránky zkopíruje do schránky a po potvrzení se účet připojí sám.")
                }
                if !trakt.usesBuiltInClient {
                    Section {
                        Button("Změnit klíče aplikace", role: .destructive) { trakt.removeClient() }
                    }
                }
            } else {
                Section {
                    LabeledContent("Stav", value: trakt.username.map { "Připojeno jako \($0)" } ?? "Připojeno")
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
            Section {
                Link("Navštívit trakt.tv", destination: URL(string: "https://trakt.tv")!)
                    .foregroundStyle(.primary)
            } footer: {
                Text("Zjisti víc o Traktu a o tom, co nabízí.")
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
