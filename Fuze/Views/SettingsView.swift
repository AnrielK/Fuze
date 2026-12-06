import Translation
import SwiftUI
import UniformTypeIdentifiers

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
    @Environment(ProfileStore.self) private var profiles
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
                    NavigationLink { ProfilesView() } label: {
                        SettingsRow(title: "Profily", symbol: "person.2", value: profiles.current?.name)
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
                    NavigationLink { SubtitleSettingsView() } label: {
                        SettingsRow(title: "Titulky", symbol: "captions.bubble")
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
                NavigationLink { DeepLSettingsView() } label: {
                    LabeledContent("DeepL", value: OnlineTranslator.deeplKey == nil ? "Nepřipojeno" : "Připojeno")
                }
                ForEach(LLMTranslator.Provider.allCases, id: \.self) { provider in
                    NavigationLink { LLMSettingsView(provider: provider) } label: {
                        LabeledContent(provider.name, value: provider.key == nil ? "Nepřipojeno" : "Připojeno")
                    }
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

/// Přehrávač: další díl, výchozí přehrávač, jazyky, překlad titulků, HDR, vyrovnávací paměť.
struct PlayerSettingsView: View {
    typealias P = PlaybackPreferences
    @AppStorage(MPVPlayer.hdrKey) private var hdr = true
    @AppStorage(MPVCore.bufferKey) private var bufferMB = 96
    @AppStorage(P.autoplayNextKey) private var autoplayNext = true
    @AppStorage(P.nextSecondsKey) private var nextSeconds = 30
    @AppStorage(P.defaultPlayerKey) private var defaultPlayer = P.Player.fuze.rawValue
    @AppStorage(P.audioKey) private var audio = ""
    @AppStorage(P.audioFallbackKey) private var audioFallback = ""

    var body: some View {
        Form {
            Section {
                Toggle("Automaticky přehrát další díl", isOn: $autoplayNext)
                NavigationLink {
                    ChoiceList(title: "Zobrazit další díl", options: P.nextSecondsOptions.map { ($0, Self.remaining($0)) },
                               selection: $nextSeconds)
                } label: {
                    LabeledContent("Zobrazit další díl", value: Self.remaining(nextSeconds))
                }
            } header: {
                Text("Další díl")
            } footer: {
                Text("Další díl se přehraje ze stejného zdroje a ve stejné kvalitě, pokud to jde. Nastavíš, jak dlouho před koncem se ukáže tlačítko Další díl.")
            }

            Section {
                NavigationLink {
                    ChoiceList(title: "Výchozí přehrávač", options: P.Player.allCases.map { ($0.rawValue, $0.name) },
                               selection: $defaultPlayer)
                } label: {
                    LabeledContent("Výchozí přehrávač", value: P.Player(rawValue: defaultPlayer)?.name ?? "")
                }
            } header: {
                Text("Přehrávání")
            } footer: {
                Text(defaultPlayer == P.Player.fuze.rawValue
                     ? "Přehrává se ve vlastním přehrávači Fuze. Jiný přehrávač nabídne i podržení zdroje."
                     : "Zdroj se po klepnutí předá vybrané aplikaci, která musí být nainstalovaná. Rozkoukané a Trakt se pak neukládají. Přehrávač Fuze nabídne podržení zdroje.")
            }

            Section {
                languageLink("Preferovaný zvuk", $audio)
                languageLink("Záložní zvuk", $audioFallback).disabled(audio.isEmpty)
                NavigationLink { SubtitleLanguageSettingsView() } label: {
                    Text("Jazyk a překlad titulků")
                }
            } header: {
                Text("Výchozí zvuk")
            } footer: {
                Text("Vybere se zvuková stopa v preferovaném jazyce, když chybí, tak v záložním, a pak podle jazyků zařízení. Změna platí od dalšího spuštění videa.")
            }

            Section {
                Toggle("HDR passthrough", isOn: $hdr)
                NavigationLink {
                    ChoiceList(title: "Vyrovnávací paměť",
                               options: MPVCore.bufferOptions.map { ($0, Self.size($0)) },
                               selection: $bufferMB)
                } label: {
                    LabeledContent("Vyrovnávací paměť", value: Self.size(bufferMB))
                }
            } header: {
                Text("Obraz")
            } footer: {
                Text((UIScreen.main.potentialEDRHeadroom > 1
                      ? "HDR10 a HLG se pošlou na displej v plném rozsahu jasu, po vypnutí se převedou do SDR. "
                      : "Tento displej HDR neumí, HDR video se převede do SDR. ")
                     + "Vyrovnávací paměť se plní dopředu i během pauzy, třetina zůstává pro skok zpátky a obraz v obraze.")
            }
        }
        .navigationTitle("Přehrávač")
    }

    private func languageLink(_ title: String, _ binding: Binding<String>, empty: String = "Bez preference") -> some View {
        NavigationLink {
            ChoiceList(title: title, options: [("", empty)] + P.languages.map { ($0.code, $0.name) }, selection: binding)
        } label: {
            LabeledContent(title, value: P.language(binding.wrappedValue)?.name ?? empty)
        }
    }

    private static func size(_ mb: Int) -> String { mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB" }

    private static func remaining(_ seconds: Int) -> String { "\(seconds) s před koncem" }
}

/// Jazyk titulků a jejich překlad.
struct SubtitleLanguageSettingsView: View {
    typealias P = PlaybackPreferences
    @AppStorage(P.subtitleKey) private var subtitle = ""
    @AppStorage(P.subtitleFallbackKey) private var subtitleFallback = ""
    @AppStorage(P.translateKey) private var translate = false
    @AppStorage(P.translateTargetKey) private var translateTarget = ""
    @AppStorage(P.translateEngineKey) private var translateEngine = P.TranslationEngine.google.rawValue
    @AppStorage(P.showOriginalKey) private var showOriginal = false
    @State private var deeplConnected = OnlineTranslator.deeplKey != nil
    @State private var llmConnected: [LLMTranslator.Provider: Bool] = [:]
    /// Umí překladač v iOS cílový jazyk? (Z angličtiny, nejčastější jazyk titulků.)
    @State private var appleStatus: LanguageAvailability.Status?

    var body: some View {
        Form {
            Section {
                languageLink("Preferované titulky", $subtitle)
                languageLink("Záložní titulky", $subtitleFallback).disabled(subtitle.isEmpty)
            } header: {
                Text("Výchozí titulky")
            } footer: {
                Text("Vyberou se titulky v preferovaném jazyce, když chybí, tak v záložním, a pak podle jazyků zařízení. Změna platí od dalšího spuštění videa.")
            }

            Section {
                Toggle("Překládat titulky", isOn: $translate)
                NavigationLink {
                    ChoiceList(title: "Překladač", options: P.TranslationEngine.allCases.map { ($0.rawValue, $0.name) },
                               selection: $translateEngine)
                } label: {
                    LabeledContent("Překladač", value: P.TranslationEngine(rawValue: translateEngine)?.name ?? "")
                }
                if translateEngine == P.TranslationEngine.deepl.rawValue {
                    NavigationLink { DeepLSettingsView() } label: {
                        LabeledContent("Účet DeepL", value: deeplConnected ? "Připojeno" : "Nepřipojeno")
                    }
                }
                if let provider = P.TranslationEngine(rawValue: translateEngine)?.llm {
                    NavigationLink { LLMSettingsView(provider: provider) } label: {
                        LabeledContent("Účet \(provider.name)", value: llmConnected[provider] == true ? "Připojeno" : "Nepřipojeno")
                    }
                }
                if translateEngine == P.TranslationEngine.offline.rawValue {
                    OfflineModelRow()
                }
                if translateEngine == P.TranslationEngine.offline.rawValue {
                    // Offline modely umí jen svoje jazyky (malý češtinu, velký i slovenštinu).
                    let languages = HyMT.isSelected ? ["cs", "sk"] : OfflineModelStore.shared.installedVariant?.languages ?? ["cs"]
                    NavigationLink {
                        ChoiceList(title: "Přeložit do",
                                   options: languages.map { ($0, P.language($0)?.name ?? $0) },
                                   selection: $translateTarget)
                    } label: {
                        LabeledContent("Přeložit do", value: P.language(translateTarget)?.name ?? "Vybrat jazyk")
                    }
                    .disabled(languages.count < 2)
                } else {
                    languageLink("Přeložit do", $translateTarget, empty: "Vybrat jazyk")
                }
                Toggle("Pod překladem ukázat originál", isOn: $showOriginal)
                    .disabled(!translate)
                NavigationLink("Vlastní náhrady v překladu") { GlossarySettingsView() }
                    .disabled(!translate)
                if translate && translateTarget.isEmpty {
                    Text("Není vybraný cílový jazyk.").foregroundStyle(.secondary)
                }
            } header: {
                Text("Překlad titulků")
            } footer: {
                Text(translationFooter)
            }

        }
        .navigationTitle("Jazyk a překlad titulků")
        .onAppear {
            deeplConnected = OnlineTranslator.deeplKey != nil
            for provider in LLMTranslator.Provider.allCases { llmConnected[provider] = provider.key != nil }
        }
        .task(id: translateTarget) {
            appleStatus = nil
            guard !translateTarget.isEmpty else { return }
            appleStatus = await LanguageAvailability().status(from: Locale.Language(identifier: "en"),
                                                               to: Locale.Language(identifier: translateTarget))
        }
    }

    private var translationFooter: String {
        let common = "Titulky se čtou s 8s předstihem a překládají dopředu, takže se rovnou ukazují přeložené. Věta rozdělená do více titulků se přeloží vcelku a pak se zase rozdělí; repliky dialogu, popisy zvuků a jména mluvčích se překládají zvlášť. Jazyk titulků se pozná sám. Funguje u textových titulků (SRT, ASS), ne u obrázkových (PGS). Po spuštění nebo přeskočení chybí prvních pár sekund titulků. Pod překladem se může ukazovat menším písmem i originál."
        switch P.TranslationEngine(rawValue: translateEngine) ?? .google {
        case .google:
            return common + "\n\nGoogle nepotřebuje klíč. Spolu s replikou se posílají dvě předchozí jako kontext. Text titulků jde na servery Googlu a jde o neoficiální rozhraní, které může přestat fungovat."
        case .deepl:
            return common + "\n\nDeepL překládá nejlépe. Předchozí repliky se posílají jako kontext (nepočítá se do limitu), takže lépe drží rod a tykání/vykání. Jeden film má zhruba 50–80 tisíc znaků, limit bezplatného klíče najdeš v Účty → DeepL."
        case .gemini, .openai, .claude:
            return common + "\n\nJazykový model (Gemini, ChatGPT nebo Claude) s vlastním API klíčem překládá nejpřirozeněji: titulky posílá po dávkách desítek replik, takže vidí celou scénu a sám pozná, kdo s kým mluví (rod, tykání a vykání), a drží návaznost. Dostane i seznam postav z TMDB. Externí titulky přeloží celé dopředu, vložené po blocích, jak je přehrávač načítá. Film je zhruba 15–30 požadavků, takže stačí i bezplatný limit Gemini; text titulků jde na servery Googlu, OpenAI nebo Anthropicu."
        case .offline:
            return common + "\n\nOffline model (OPUS-MT od Helsinki-NLP, licence CC BY 4.0) běží celý v telefonu bez internetu. Překládá z angličtiny, takže zapni anglické titulky: malý do češtiny, velký (tc-big) do češtiny i slovenštiny a výrazně kvalitněji, ale je pomalejší. Z několika variant překladu vybírá tu, která ve scéně drží stejné tykání nebo vykání. Když navazuje na předchozí repliku, vidí model i ji a lépe drží číslo, rod a oslovení („Hectore, Parisi, pojďte.“ → „Napijte se se mnou.“); překlad pak trvá asi o polovinu déle. Rod mluvčího a oslovených pozná z oslovení v replikách („Helen, …“, „…, sir“), z popisků pro neslyšící a z postav v TMDB (potřebuje klíč TMDB); pak píše „Přišla jsem sama“ místo „Přišel jsem sám“. Rozpoznání hlasu pozná muže a ženu ze zvuku titulku (model voice-gender-classifier, MIT); zvuk bere z mezipaměti přehrávače, takže nic navíc nestahuje. Jména postav z TMDB skloňuje podle českých pravidel a rodu postavy („s Parisem“, ne „s Paříží“; „Briseis byla“, ne „Briseis byl“). Externí titulky (z addonu nebo WebDAV) přeloží celé dopředu od místa, kde zrovna jsi, takže nechybí ani po přeskočení. Kvalita je slabší než u DeepL."
        case .onDevice:
            let status = switch appleStatus {
            case .installed: "Jazykový balíček pro tento jazyk je stažený."
            case .supported: "Překladač v iOS tento jazyk umí, balíček se stáhne při prvním použití."
            case .unsupported: "Překladač v iOS tento jazyk zatím neumí, zvol jiný překladač."
            default: "Zjišťuji, jestli překladač v iOS tento jazyk umí…"
            }
            return common + "\n\nPřeklad v zařízení nic neposílá na internet. " + status + " Jazykové balíčky spravuješ v Nastavení → Aplikace → Překladač."
        }
    }

    private func languageLink(_ title: String, _ binding: Binding<String>, empty: String = "Bez preference") -> some View {
        NavigationLink {
            ChoiceList(title: title, options: [("", empty)] + P.languages.map { ($0.code, $0.name) }, selection: binding)
        } label: {
            LabeledContent(title, value: P.language(binding.wrappedValue)?.name ?? empty)
        }
    }
}

/// Vzhled titulků.
struct SubtitleSettingsView: View {
    typealias P = PlaybackPreferences
    @AppStorage(P.subtitleSizeKey) private var size = 1.0
    @AppStorage(P.subtitleColorKey) private var color = "#FFFFFF"
    @AppStorage(P.subtitleBackgroundKey) private var background = false
    @AppStorage(P.subtitleBoldKey) private var bold = true
    @AppStorage(P.subtitlePositionKey) private var position = 100
    @State private var cacheUsage = TranslationCache.usage()
    @State private var confirmingClear = false

    var body: some View {
        Form {
            Section {
                ZStack(alignment: .bottom) {
                    LinearGradient(colors: [.gray.opacity(0.5), .black], startPoint: .top, endPoint: .bottom)
                    Text("Ukázka titulků\nNa druhém řádku")
                        .font(.system(size: 17 * size, weight: bold ? .semibold : .regular))
                        .foregroundStyle(P.color(color))
                        .multilineTextAlignment(.center)
                        .shadow(color: .black, radius: background ? 0 : 2)
                        .padding(.horizontal, background ? 8 : 0)
                        .padding(.vertical, background ? 3 : 0)
                        .background(background ? Color.black.opacity(0.6) : .clear, in: .rect(cornerRadius: 5))
                        .padding(.bottom, 10 + CGFloat(100 - position) * 3)
                }
                .frame(height: 170)
                .clipShape(.rect(cornerRadius: 12))
                .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
            }
            Section {
                Picker("Velikost", selection: $size) {
                    ForEach(P.sizeOptions, id: \.0) { Text($0.1).tag($0.0) }
                }
                Picker("Barva", selection: $color) {
                    ForEach(P.colorOptions, id: \.0) { option in
                        Text(option.1).tag(option.0)
                    }
                }
                Picker("Umístění", selection: $position) {
                    ForEach(P.positionOptions, id: \.0) { Text($0.1).tag($0.0) }
                }
                Toggle("Tučné písmo", isOn: $bold)
                Toggle("Tmavé pozadí", isOn: $background)
            } footer: {
                Text("Vzhled platí pro všechny titulky včetně stylovaných (ASS) i pro přeložené. Změna platí od dalšího spuštění videa.")
            }
            Section {
                NavigationLink { SubtitleLanguageSettingsView() } label: {
                    Text("Jazyk a překlad titulků")
                }
            }
            Section {
                LabeledContent("Uložené překlady", value: cacheUsage.videos == 0 ? "žádné"
                    : "\(cacheUsage.videos) \(cacheUsage.videos == 1 ? "video" : cacheUsage.videos < 5 ? "videa" : "videí"), \(ByteCountFormatter.string(fromByteCount: cacheUsage.bytes, countStyle: .file))")
                Button("Vymazat přeložené titulky", systemImage: "trash", role: .destructive) { confirmingClear = true }
                    .disabled(cacheUsage.videos == 0)
                    .confirmationDialog("Vymazat všechny uložené překlady titulků?", isPresented: $confirmingClear,
                                        titleVisibility: .visible) {
                        Button("Vymazat", role: .destructive) {
                            TranslationCache.clear()
                            Task { await OfflineTranslator.shared.clearCache() }
                            cacheUsage = TranslationCache.usage()
                        }
                    }
            } footer: {
                Text("Přeložené titulky se ukládají na 7 dní, aby se při dalším přehrání nepřekládaly znovu. Po vymazání se přeloží znovu s aktuálním nastavením překladu.")
            }
        }
        .navigationTitle("Titulky")
        .onAppear { cacheUsage = TranslationCache.usage() }
    }
}

/// Profily: každý má vlastní nastavení, widgety, addony a účet Trakt.
struct ProfilesView: View {
    @Environment(ProfileStore.self) private var profiles
    @State private var adding = false
    @State private var newName = ""
    @State private var renaming: Profile?
    @State private var renameText = ""

    var body: some View {
        @Bindable var profiles = profiles
        Form {
            Section {
                ForEach(profiles.profiles) { profile in
                    Button { profiles.select(profile.id) } label: {
                        HStack(spacing: 14) {
                            ProfileAvatar(profile: profile, size: 34)
                            Text(profile.name).foregroundStyle(.primary)
                            Spacer()
                            if profile.id == profiles.currentID {
                                Image(systemName: "checkmark").fontWeight(.semibold)
                            }
                        }
                    }
                    .contextMenu {
                        Button("Přejmenovat", systemImage: "pencil") {
                            renameText = profile.name
                            renaming = profile
                        }
                        if profile.id != profiles.currentID {
                            Button("Smazat", systemImage: "trash", role: .destructive) { profiles.delete(profile.id) }
                        }
                    }
                }
                .onMove { profiles.move(from: $0, to: $1) }
            } footer: {
                Text("Každý profil má vlastní nastavení, widgety, addony, rozkoukané a účet Trakt. Podržením profilu otevřeš další volby. Po přepnutí se aplikace načte znovu.")
            }
            Section {
                Button {
                    newName = ""
                    adding = true
                } label: {
                    Label("Přidat profil", systemImage: "plus")
                }
                .foregroundStyle(.primary)
            }
            Section {
                Toggle("Vybrat profil při spuštění", isOn: $profiles.selectAtLaunch)
            } header: {
                Text("Spuštění")
            } footer: {
                Text("Když je vypnuté, aplikace se otevře rovnou v naposledy použitém profilu. Platí jen pro toto zařízení.")
            }
        }
        .navigationTitle("Profily")
        .alert("Nový profil", isPresented: $adding) {
            TextField("Jméno", text: $newName)
            Button("Zrušit", role: .cancel) {}
            Button("Vytvořit") { profiles.add(name: newName) }
        } message: {
            Text("Nový profil začíná s čistým nastavením, widgety a addony.")
        }
        .alert("Přejmenovat profil", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Jméno", text: $renameText)
            Button("Zrušit", role: .cancel) {}
            Button("Uložit") {
                if let renaming { profiles.rename(renaming.id, to: renameText) }
            }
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

/// Stažení a smazání offline překladového modelu.
private struct OfflineModelRow: View {
    @State private var store = OfflineModelStore.shared
    @State private var variant = OfflineModelStore.shared.active ?? .tagged2
    @AppStorage(PlaybackPreferences.translateTargetKey) private var translateTarget = ""
    @AppStorage(OfflineTranslator.contextKey) private var usesContext = true
    @AppStorage(OfflineTranslator.genderKey) private var usesGenderHints = true
    @AppStorage(VoiceGenderSettings.key) private var voiceGender = false
    @AppStorage(OfflineTranslator.namesKey) private var declinesNames = true
    @AppStorage(OfflineTranslator.formalityKey) private var formality = 0
    @AppStorage(AddressPlanner.enabledKey) private var aiAddress = true
    @AppStorage(SpeakerDiagnostics.key) private var diagnostics = false
    @State private var voiceStore = VoiceModelStore.shared
    @State private var hyMT = HyMTModelStore.shared
    @AppStorage(HyMT.engineKey) private var offlineEngine = "opus"
    @State private var pickingFolder = false
    @AppStorage(HyMT.sourceKey) private var hyMTSource = HyMT.Source.original.rawValue

    var body: some View {
        Group {
            Picker("Překladový model", selection: $offlineEngine) {
                Text("OPUS-MT").tag("opus")
                Text("Hy-MT3 1.8B (zkušební)").tag("hymt")
            }
            if offlineEngine == "hymt" {
                hyMTControls
            } else if let phase = store.phase {
                LabeledContent(phase.title) {
                    if let progress = store.progress, phase == .downloading {
                        ProgressView(value: progress).frame(width: 120)
                    } else {
                        ProgressView()
                    }
                }
                if phase == .downloading {
                    Button("Zrušit stahování", role: .destructive) { store.cancelDownload() }
                }
            } else {
                Picker("Model", selection: $variant) {
                    ForEach(OfflineModelStore.Variant.allCases) { option in
                        Text(store.installed[option] != nil ? "\(option.name) ✓" : option.name).tag(option)
                    }
                }
                .onChange(of: variant) { store.activate(variant) }
                if store.installed[variant] != nil {
                    if store.isOutdated(variant) {
                        Button("Aktualizovat model (několikrát rychlejší)", systemImage: "arrow.down.circle") {
                            download()
                        }
                    }
                    Button("Smazat tento model", role: .destructive) { Task { await store.remove(variant) } }
                } else {
                    Button("Stáhnout tento model", systemImage: "arrow.down.circle") { download() }
                    if let active = store.active {
                        Text("Do stažení se překládá modelem \(active.shortName).")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !store.installedVariants.isEmpty {
                    DisclosureGroup("Stažené modely (\(store.installedVariants.count))") {
                        ForEach(store.installedVariants) { option in
                            Button {
                                variant = option
                            } label: {
                                LabeledContent {
                                    Text(ByteCountFormatter.string(fromByteCount: store.sizeOnDisk(option), countStyle: .file))
                                } label: {
                                    Label(option.shortName,
                                          systemImage: store.active == option ? "checkmark.circle.fill" : "circle")
                                }
                            }
                            .tint(.primary)
                        }
                        Text("Přepnutím se model nemaže. Smazat ho jde vybráním a tlačítkem Smazat tento model.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if store.isInstalled {
                    hintControls
                    NavigationLink("Rychlost překladu") { OfflineSpeedView() }
                }
            }
            if offlineEngine != "hymt", let error = store.error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .onChange(of: offlineEngine) { Task { await OfflineTranslator.shared.clearCache() } }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let folder) = result { Task { await hyMT.connect(folder) } }
        }
        .onAppear { if translateTarget.isEmpty { translateTarget = "cs" } }
    }

    /// Nastavení kontextu, rodu a oslovení (pro OPUS-MT i Hy-MT3).
    @ViewBuilder private var hintControls: some View {
        Toggle("Navazovat na předchozí repliku", isOn: $usesContext)
        Toggle("Rod mluvčího a oslovených", isOn: $usesGenderHints)
        Toggle("Skloňovat jména postav", isOn: $declinesNames)
        Picker("Oslovení", selection: $formality) {
            Text("Podle scény").tag(0)
            Text("Raději tykat").tag(-1)
            Text("Raději vykat").tag(1)
        }
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Oslovení a rod podle AI", isOn: $aiAddress)
                .disabled(!usesGenderHints)
            Text(AddressPlanner.provider.map {
                "\($0.name) jednou projde titulky a určí, kdo komu tyká, vyká a jakého je rodu. Překládá offline model, rozpis se uloží k filmu."
            } ?? "Potřebuje API klíč pro Gemini, Claude nebo ChatGPT (Účty).")
                .font(.caption).foregroundStyle(.secondary)
        }
        Toggle("Rozpoznávat hlas (muž, nebo žena)", isOn: $voiceGender)
            .disabled(!usesGenderHints)
            .onChange(of: voiceGender) {
                if voiceGender, !voiceStore.isInstalled { Task { await voiceStore.download() } }
            }
        Toggle("Ukazovat rozpoznání pod titulkem", isOn: $diagnostics)
        if voiceGender {
            if voiceStore.progress != nil {
                LabeledContent("Stahuji model hlasu") { ProgressView() }
            } else if !voiceStore.isInstalled {
                Button("Stáhnout model hlasu (asi 60 MB)", systemImage: "arrow.down.circle") {
                    Task { await voiceStore.download() }
                }
            } else if voiceStore.isOutdated {
                Button("Aktualizovat model hlasu (rozliší i dva muže nebo dvě ženy)",
                       systemImage: "arrow.triangle.2.circlepath") {
                    Task { await voiceStore.download() }
                }
            }
            if let error = voiceStore.error { Text(error).font(.caption).foregroundStyle(.red) }
        }
    }

    /// Zkušební model Hy-MT3 1.8B (MLX): stažení, smazání a stejná nastavení rodu a oslovení.
    @ViewBuilder private var hyMTControls: some View {
        Picker("Model", selection: $hyMTSource) {
            ForEach(HyMT.Source.allCases) { Text($0.name).tag($0.rawValue) }
        }
        .onChange(of: hyMTSource) { Task { await hyMT.refresh() } }
        if let progress = hyMT.progress {
            LabeledContent("Stahuji Hy-MT3") { ProgressView(value: progress).frame(width: 120) }
            Text("Nech aplikaci otevřenou, stahování běží jen v popředí.").font(.caption).foregroundStyle(.secondary)
            Button("Zrušit stahování", role: .destructive) { hyMT.cancel() }
        } else if hyMT.isInstalled {
            if let name = hyMT.externalName {
                LabeledContent("Model ze složky", value: name)
            } else {
                LabeledContent("Stažený model",
                               value: "Hy-MT3 1.8B, \(ByteCountFormatter.string(fromByteCount: hyMT.sizeOnDisk, countStyle: .file))")
            }
            NavigationLink("Parametry modelu") { HyMTParametersView() }
            hintControls
            if hyMT.externalName != nil {
                Button("Odpojit složku s modelem", role: .destructive) { Task { await hyMT.disconnect() } }
            } else {
                Button("Smazat model", role: .destructive) { Task { await hyMT.remove() } }
            }
        } else {
            Button(hyMTSource == HyMT.Source.trained.rawValue ? "Stáhnout dotrénovaný Hy-MT3 (asi 1,9 GB)"
                   : "Stáhnout Hy-MT3 (asi 1,9 GB)", systemImage: "arrow.down.circle") { hyMT.download() }
            Button("Použít model z jiné aplikace", systemImage: "folder") { pickingFolder = true }
            Text("Třeba z AIChat: Na mém iPhonu › AIChat › Models › MLX › složka modelu. Model se nekopíruje.")
                .font(.caption).foregroundStyle(.secondary)
            Text("AI překladač od Tencentu, běží v iPhonu na GPU. Chápe kontext a pokyny k rodu a oslovení, "
                 + "je ale pomalejší než OPUS-MT a potřebuje iPhone s 8 GB paměti.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let error = hyMT.error { Text(error).font(.caption).foregroundStyle(.red) }
    }

    private func download() {
        translateTarget = "cs"
        Task { await store.download(variant) }
    }
}

/// Na čem offline model běží a jak rychle.
private struct OfflineSpeedView: View {
    typealias Units = OfflineTranslator.Units
    @AppStorage(Units.key) private var units = Units.all.rawValue
    @State private var results: [OfflineTranslator.BenchmarkResult] = []
    @State private var measuring = false

    var body: some View {
        Form {
            Section {
                Picker("Výpočet", selection: $units) {
                    ForEach(Units.allCases) { Text($0.name).tag($0.rawValue) }
                }
                .onChange(of: units) { Task { await OfflineTranslator.shared.unload() } }
            } footer: {
                Text("Automaticky nechá výběr na systému. Neural Engine bývá nejúspornější, GPU někdy rychlejší. Změna platí od další repliky.")
            }
            Section {
                Button(measuring ? "Měřím…" : "Změřit rychlost", systemImage: "stopwatch") {
                    Task {
                        measuring = true
                        results = await OfflineTranslator.shared.benchmark()
                        measuring = false
                    }
                }
                .disabled(measuring)
                ForEach(results) { result in
                    LabeledContent(result.units.name, value: result.milliseconds.map { "\(Int($0.rounded())) ms na repliku" } ?? "nefunguje")
                }
                if let best = results.filter({ $0.milliseconds != nil }).min(by: { $0.milliseconds! < $1.milliseconds! }) {
                    Button("Použít nejrychlejší (\(best.units.name))") { units = best.units.rawValue }
                }
            } footer: {
                Text("Přeloží několik vět na každé jednotce. První měření může trvat déle, systém si model připravuje.")
            }
        }
        .navigationTitle("Rychlost překladu")
    }
}

/// Účet DeepL: ověření klíče, uložení do Keychainu a spotřeba znaků.
struct DeepLSettingsView: View {
    @State private var connected = OnlineTranslator.deeplKey != nil
    @State private var input = ""
    @State private var usage: (used: Int, limit: Int)?
    @State private var loading = false
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                LabeledContent("Stav", value: connected ? "Připojeno" : "Nepřipojeno")
                if connected {
                    LabeledContent("Využito tento měsíc") {
                        if let usage {
                            Text("\(usage.used.formatted()) z \(usage.limit.formatted())")
                        } else if loading {
                            ProgressView()
                        } else {
                            Text("–")
                        }
                    }
                    if let usage {
                        ProgressView(value: Double(usage.used), total: Double(max(usage.limit, 1)))
                    }
                    Button("Obnovit", systemImage: "arrow.clockwise") { Task { await refresh() } }
                        .disabled(loading)
                    Button("Odebrat klíč", role: .destructive) {
                        Keychain.delete(OnlineTranslator.deeplKeychainKey)
                        connected = false
                        usage = nil
                        message = nil
                    }
                } else {
                    SecureField("API klíč DeepL", text: $input)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(loading ? "Ověřuji…" : "Ověřit a uložit") { Task { await save() } }
                        .disabled(loading || input.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let message { Text(message).font(.caption).foregroundStyle(.red) }
            } footer: {
                Text("Klíč se před uložením ověří u DeepL a uloží se do Keychainu. Bezplatný účet má měsíční limit znaků, jeho aktuální výši ukazuje řádek Využito. Předchozí repliky posílané jako kontext se do limitu nepočítají.")
            }
            Section {
                Link("Získat klíč zdarma na deepl.com", destination: URL(string: "https://www.deepl.com/pro-api")!)
                    .foregroundStyle(.primary)
            } footer: {
                Text("Po registraci najdeš klíč v účtu v sekci API Keys. Klíč bezplatného účtu končí na „:fx“.")
            }
        }
        .navigationTitle("DeepL")
        .task { if connected { await refresh() } }
    }

    private func save() async {
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        loading = true
        defer { loading = false }
        do {
            usage = try await OnlineTranslator.deeplUsage(key: key)
            guard Keychain.write(Data(key.utf8), for: OnlineTranslator.deeplKeychainKey) else {
                message = "Klíč funguje, ale nepodařilo se ho uložit do Keychainu."
                return
            }
            input = ""
            message = nil
            connected = true
        } catch {
            message = error.localizedDescription
        }
    }

    private func refresh() async {
        loading = true
        defer { loading = false }
        do {
            usage = try await OnlineTranslator.deeplUsage()
            message = nil
        } catch {
            message = error.localizedDescription
        }
    }
}

/// Vlastní slovníček náhrad v přeloženém textu (Glossary).
struct GlossarySettingsView: View {
    @State private var entries = Glossary.loadEntries()

    var body: some View {
        Form {
            Section {
                ForEach($entries) { $entry in
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("Najít (např. Šla jsem, jedla)", text: $entry.find)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        TextField("Nahradit (např. Chodila jsem, jedla)", text: $entry.replace)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
                .onDelete { entries.remove(atOffsets: $0) }
                Button("Přidat náhradu", systemImage: "plus") {
                    entries.append(GlossaryEntry(find: "", replace: ""))
                }
            } footer: {
                Text("Náhrady se použijí na hotový překlad při zobrazení, u všech způsobů překladu. Hledá se "
                     + "celá fráze bez ohledu na velikost písmen; velké písmeno na začátku věty zůstane. Projeví "
                     + "se při dalším spuštění přehrávání.")
            }
        }
        .navigationTitle("Vlastní náhrady")
        .toolbar { EditButton() }
        .onChange(of: entries) { Glossary.save(entries) }
    }
}

/// Účet Gemini nebo ChatGPT pro překlad titulků: API klíč (Keychain) a model.
struct LLMSettingsView: View {
    let provider: LLMTranslator.Provider
    @State private var connected = false
    @State private var input = ""
    @State private var model = ""
    @State private var loading = false
    @State private var message: String?
    @State private var sample: String?
    @State private var temporaryFailure = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Stav", value: connected ? "Připojeno" : "Nepřipojeno")
                if connected {
                    Button(loading ? "Zkouším…" : "Vyzkoušet překlad", systemImage: "checkmark.circle") {
                        Task { await test(key: provider.key ?? "") }
                    }
                    .disabled(loading)
                    Button("Odebrat klíč", role: .destructive) {
                        Keychain.delete(provider.keychainKey)
                        connected = false
                        sample = nil
                        message = nil
                    }
                } else {
                    SecureField("API klíč \(provider.name)", text: $input)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(loading ? "Ověřuji…" : "Ověřit a uložit") { Task { await save() } }
                        .disabled(loading || input.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let sample { LabeledContent("„Hello, how are you?“", value: sample) }
                if let message { Text(message).font(.caption).foregroundStyle(.red) }
            } footer: {
                Text("Klíč se před uložením ověří krátkým překladem a uloží se do Keychainu.")
            }
            Section {
                TextField(provider.defaultModel, text: $model)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: model) { UserDefaults.standard.set(model, forKey: provider.modelKey) }
            } header: {
                Text("Model")
            } footer: {
                Text(modelFooter)
            }
            Section {
                Link("Získat klíč", destination: provider.keyURL).foregroundStyle(.primary)
            }
        }
        .navigationTitle(provider.name)
        .onAppear {
            connected = provider.key != nil
            model = UserDefaults.standard.string(forKey: provider.modelKey) ?? ""
        }
    }

    private var modelFooter: String {
        let empty = "Prázdné = \(provider.defaultModel). "
        switch provider {
        case .gemini:
            return empty + "Když je přetížený, zkus jiný, třeba gemini-flash-latest nebo gemini-flash-lite-latest. "
                + "Bezplatný limit platí pro modely Flash a Flash-Lite; přesná čísla ukazuje Google AI Studio."
        case .openai:
            return empty + "Použije se jakýkoli model z účtu OpenAI, API se platí podle spotřeby."
        case .claude:
            return empty + "Haiku je levný a rychlý (film vyjde pod korunu), claude-sonnet-5-5 překládá lépe "
                + "a dráž. API se platí předplaceným kreditem; předplatné Max a Team zahrnuje měsíční kredit."
        }
    }

    private func save() async {
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // Přetížený model nebo limit neznamená špatný klíč: uloží se i tak.
        guard await test(key: key) || temporaryFailure else { return }
        guard Keychain.write(Data(key.utf8), for: provider.keychainKey) else {
            message = "Klíč funguje, ale nepodařilo se ho uložit do Keychainu."
            return
        }
        input = ""
        connected = true
    }

    @discardableResult
    private func test(key: String) async -> Bool {
        loading = true
        defer { loading = false }
        do {
            sample = try await LLMTranslator.check(provider: provider, key: key, model: provider.model)
            message = nil
            temporaryFailure = false
            return true
        } catch {
            sample = nil
            temporaryFailure = (error as? LLMTranslator.LLMError)?.isTemporary == true
            message = error.localizedDescription + (temporaryFailure && !connected
                ? " Klíč se uloží, ověří se při překladu." : "")
            return false
        }
    }
}

/// Parametry generování modelu Hy-MT3 (teplota, výběr tokenů, opakování, délka, kontext).
private struct HyMTParametersView: View {
    private typealias Key = HyMTParameters.Key
    private static let base = HyMTParameters.defaults
    @AppStorage(Key.temperature.rawValue) private var temperature = base.temperature
    @AppStorage(Key.topP.rawValue) private var topP = base.topP
    @AppStorage(Key.minP.rawValue) private var minP = base.minP
    @AppStorage(Key.topK.rawValue) private var topK = base.topK
    @AppStorage(Key.repetitionPenalty.rawValue) private var repetition = base.repetitionPenalty
    @AppStorage(Key.maxTokens.rawValue) private var maxTokens = base.maxTokens
    @AppStorage(Key.contextLines.rawValue) private var contextLines = base.contextLines
    @AppStorage(Key.instructions.rawValue) private var instructions = base.instructions

    var body: some View {
        Form {
            Section {
                slider("Teplota", value: $temperature, range: 0...1.5, step: 0.05)
                slider("Top-P", value: $topP, range: 0.05...1, step: 0.01)
                slider("Min-P", value: $minP, range: 0...0.5, step: 0.01)
                Stepper(value: $topK, in: 0...200, step: 5) {
                    LabeledContent("Top-K", value: topK == 0 ? "vypnuto" : "\(topK)")
                }
                slider("Penalizace opakování", value: $repetition, range: 1...1.5, step: 0.01)
                Button("Obnovit doporučené hodnoty", systemImage: "arrow.counterclockwise") {
                    HyMTParameters.reset()
                    temperature = Self.base.temperature
                    topP = Self.base.topP
                    minP = Self.base.minP
                    topK = Self.base.topK
                    repetition = Self.base.repetitionPenalty
                    maxTokens = Self.base.maxTokens
                    contextLines = Self.base.contextLines
                    instructions = Self.base.instructions
                }
            } header: {
                Text("Generování")
            } footer: {
                Text("Nižší teplota dává stálejší a doslovnější překlad, vyšší volnější, ale občas i chyby. "
                     + "Doporučeno: teplota 0,2, Top-P 0,6, Top-K 20, penalizace 1,05 (Tencent doporučuje teplotu 0,7). "
                     + "Po změně se filmy přeloží znovu.")
            }
            Section {
                Stepper(value: $maxTokens, in: 64...1024, step: 32) {
                    LabeledContent("Max. délka repliky", value: "\(maxTokens) tokenů")
                }
                Stepper(value: $contextLines, in: 0...6) {
                    LabeledContent("Předchozí repliky jako kontext", value: "\(contextLines)")
                }
                Toggle("Pokyny k rodu a oslovení v zadání", isOn: $instructions)
            } header: {
                Text("Délka a kontext")
            } footer: {
                Text("Víc předchozích replik pomůže s rodem a navázáním, ale každá replika se pak překládá déle. "
                     + "Kontext platí jen při zapnutém „Navazovat na předchozí repliku“. Pokyny malý model často "
                     + "nepochopí a překládá s nimi hůř; rod a oslovení se pak opravují až v hotovém překladu.")
            }
        }
        .navigationTitle("Parametry Hy-MT3")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { Task { await OfflineTranslator.shared.clearCache() } }
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(title, value: value.wrappedValue.formatted(.number.precision(.fractionLength(2))))
            Slider(value: value, in: range, step: step)
        }
    }
}
