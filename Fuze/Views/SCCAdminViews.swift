import SwiftUI

/// Nastavení → Stream Cinema: přihlášení k databázi (stejný účet jako iOS-SCC).
struct SCCAccountView: View {
    @State private var account = SCCAccount.shared
    @State private var username = ""
    @State private var password = ""
    @State private var registering = false
    @State private var working = false
    @State private var error: String?

    var body: some View {
        Form {
            if account.server == nil {
                Section {
                    Label("Nejdřív nainstaluj doplněk Stream Cinema (přes https) v Nastavení → Doplňky. Přihlášení jde na jeho server.",
                          systemImage: "puzzlepiece.extension")
                        .foregroundStyle(.secondary)
                }
            } else if let user = account.user {
                Section {
                    LabeledContent("Uživatel", value: user.username)
                    LabeledContent("Role", value: user.role.title)
                    if let host = account.server.flatMap({ URL(string: $0)?.host() }) {
                        LabeledContent("Server", value: host)
                    }
                    Button("Odhlásit", role: .destructive) {
                        Task { await account.signOut() }
                    }
                } footer: {
                    Text(user.role >= .editor
                         ? "U titulu, který v databázi chybí, najdeš v detailu místo Přehrát tlačítko Přidat do databáze."
                         : "Přidávat do databáze může role Editor nebo Admin. Roli mění admin.")
                }
                if user.role >= .admin {
                    SCCMaintenanceSection()
                }
            } else {
                Section {
                    TextField("Uživatelské jméno", text: $username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Heslo", text: $password)
                        .textContentType(registering ? .newPassword : .password)
                    Button {
                        Task { await signIn() }
                    } label: {
                        HStack {
                            Text(registering ? "Vytvořit účet" : "Přihlásit")
                            if working { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(working || username.isEmpty || password.isEmpty || account.server == nil)
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let error { Text(error).foregroundStyle(.red) }
                        if let host = account.server.flatMap({ URL(string: $0)?.host() }) {
                            Text("Přihlášení jde na server \(host).")
                        }
                        Button(registering ? "Už mám účet" : "Nemám účet – vytvořit") { registering.toggle() }
                            .font(.footnote)
                    }
                }
            }
        }
        .navigationTitle("Stream Cinema")
        .navigationBarTitleDisplayMode(.inline)
        .task { await account.refreshUser() }
    }

    private func signIn() async {
        working = true
        error = nil
        defer { working = false }
        do {
            try await account.signIn(username: username.trimmingCharacters(in: .whitespaces),
                                     password: password, register: registering)
            password = ""
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Průběh importu z TMDB do databáze (skleněné okno jako zdroje).
struct SCCImportSheet: View {
    let title: String
    let tmdbID: Int
    let series: Bool
    /// Aktualizace existujícího titulu z TMDB (stejný import, jiné texty).
    var updating = false
    var onDone: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String] = []
    @State private var progress: Double?
    @State private var finished: String?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Group {
                    if finished != nil {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    } else if error != nil {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    } else {
                        ProgressView()
                    }
                }
                .font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(finished != nil ? (updating ? "Aktualizováno z TMDB" : "Přidáno do databáze")
                         : error != nil ? (updating ? "Aktualizace se nezdařila" : "Import se nezdařil")
                         : (updating ? "Aktualizuji z TMDB" : "Přidávám do databáze"))
                        .font(.fuzeRowTitle)
                    Text(title).font(.fuzeSubtitle).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if let progress, finished == nil, error == nil {
                ProgressView(value: progress)
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(lines.suffix(6).enumerated()), id: \.offset) { _, line in
                    Text(line).font(.footnote).foregroundStyle(.secondary)
                }
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            }
            Spacer(minLength: 0)
            Button {
                dismiss()
            } label: {
                Text(finished != nil || error != nil ? "Hotovo" : "Zavřít")
                    .font(.fuzeCardTitle)
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity, minHeight: 42)
                    .background(.white, in: .rect(cornerRadius: 13))
            }
            .buttonStyle(.plain)
        }
        .padding(24)
        .task { await run() }
    }

    private func run() async {
        do {
            for try await event in SCCAccount.shared.importFromTMDB(tmdbID: tmdbID, series: series) {
                if let message = event.message { lines.append(message) }
                if let done = event.raw["done"] as? Double, let total = event.raw["total"] as? Double, total > 0 {
                    progress = done / total
                }
                switch event.step {
                case "done":
                    var summary = event.raw["status"] as? String == "updated" ? "Aktualizováno" : "Vloženo"
                    if let seasons = event.raw["seasons"] as? Int, let episodes = event.raw["episodes"] as? Int {
                        summary += " · \(seasons) řad, \(episodes) dílů"
                    }
                    lines.append(summary)
                    finished = event.id
                    if let id = event.id { onDone(id) }
                case "error":
                    error = event.message ?? "Neznámá chyba"
                default:
                    break
                }
            }
            if finished == nil && error == nil { error = "Spojení se serverem skončilo před dokončením." }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

/// Přidat streamy: u filmu rovnou test, u seriálu nejdřív výběr řady a dílu.
/// Správa streamů titulu: uložené streamy, nebo rovnou hledání nových. U seriálu nejdřív díl.
struct SCCAddStreamsSheet: View {
    @Environment(\.dismiss) private var dismiss
    enum Mode { case saved, add, edit }
    let mediaID: String
    let title: String
    let series: Bool
    var year: String? = nil
    var mode: Mode = .add
    /// Dotazy pro Hellspy (epizoda: „Seriál S01E04“); jinak název a rok.
    var terms: [String]? = nil
    /// Úprava seriálu: plakát v hlavičce „Údaje seriálu“ a obnovení po uložení.
    var poster: URL? = nil
    var onSaved: () -> Void = {}

    private var searchTerms: [String] { terms ?? ([title] + (year.map { ["\(title) \($0)"] } ?? [])) }

    var body: some View {
        NavigationStack {
            Group {
                if series {
                    SCCChildrenList(parentID: mediaID, title: title, showTitle: title, level: .seasons, mode: mode,
                                    seriesPoster: poster, onSaved: onSaved)
                } else if mode == .edit {
                    SCCMediaEditView(mediaID: mediaID)
                } else if mode == .saved {
                    SCCSavedStreamsView(mediaID: mediaID, title: title, terms: searchTerms)
                } else {
                    SCCStreamSearchView(mediaID: mediaID, title: title, terms: searchTerms)
                }
            }
            .toolbar {
                // Streamy a hledání mají vlastní křížek (i když jsou otevřené o úroveň níž).
                if series || mode == .edit {
                    ToolbarItem(placement: .topBarTrailing) { SCCCloseButton() }
                }
            }
        }
        // Na celém zásobníku: křížek zavře okno i z vnořených stránek (řady, díly, hledání).
        .environment(\.sccCloseSheet, SCCCloseAction { dismiss() })
    }
}

/// Zavření celého okna správy streamů i z vnořené stránky (dismiss by jen vrátil o krok zpět).
struct SCCCloseAction {
    let run: () -> Void
    func callAsFunction() { run() }
}

extension EnvironmentValues {
    @Entry var sccCloseSheet: SCCCloseAction? = nil
}

private struct SCCCloseButton: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.sccCloseSheet) private var close
    var body: some View {
        Button { if let close { close() } else { dismiss() } } label: { Image(systemName: "xmark") }
            .accessibilityLabel("Zavřít")
    }
}

/// Řady seriálu, nebo díly řady, s počtem uložených streamů.
private struct SCCChildrenList: View {
    enum Level { case seasons, episodes }
    let parentID: String
    let title: String
    let showTitle: String
    let level: Level
    var mode: SCCAddStreamsSheet.Mode = .add
    /// Hlavička seznamu dílů: plakát a počet dílů řady.
    var header: SCCAccount.Child? = nil
    /// Úprava seriálu: hlavička seznamu řad vede na údaje seriálu.
    var seriesPoster: URL? = nil
    var onSaved: () -> Void = {}

    @State private var children: [SCCAccount.Child]?
    @State private var error: String?
    @State private var editing: EditTarget?

    struct EditTarget: Identifiable { let id: String }

    var body: some View {
        List {
            Group {
                if level == .seasons && mode == .edit {
                    // Úprava: nahoře údaje celého seriálu, pod nimi řady.
                    ZStack {
                        NavigationLink {
                            SCCMediaEditView(mediaID: parentID, embedded: true, onSaved: onSaved)
                        } label: { EmptyView() }.opacity(0)
                        headerRow(poster: seriesPoster, title: "Údaje seriálu", subtitle: title, link: true)
                    }
                } else if level == .episodes, let header {
                    if mode == .edit {
                        // Úprava řady přímo na stránce s díly.
                        ZStack {
                            NavigationLink {
                                SCCMediaEditView(mediaID: parentID, embedded: true, onSaved: onSaved)
                            } label: { EmptyView() }.opacity(0)
                            headerRow(poster: header.poster, title: "Údaje řady",
                                      subtitle: "\(title) · \(countText(children?.count ?? header.count))", link: true)
                        }
                    } else {
                        headerRow(poster: header.poster, title: title,
                                  subtitle: countText(children?.count ?? header.count), link: false)
                            .contextMenu {
                                Button { editing = EditTarget(id: parentID) } label: { Label("Upravit řadu", systemImage: "pencil") }
                            }
                    }
                }
                if let error {
                    Text(error).foregroundStyle(.secondary)
                } else if let children {
                    if children.isEmpty {
                        Text(level == .seasons ? "Seriál zatím nemá v databázi žádné řady." : "Řada nemá žádné díly.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(children) { child in
                        // Neviditelný odkaz pod řádkem: bez systémové šipky, vpravo vlastní kulaté tlačítko.
                        ZStack {
                            NavigationLink { destination(child) } label: { EmptyView() }.opacity(0)
                            row(child)
                        }
                        .contextMenu {
                            Button { editing = EditTarget(id: child.id) } label: {
                                Label(level == .seasons ? "Upravit řadu" : "Upravit díl", systemImage: "pencil")
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button { editing = EditTarget(id: child.id) } label: { Label("Upravit", systemImage: "pencil") }
                                .tint(.gray)
                        }
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .containerBackground(.clear, for: .navigation)
        .navigationTitle(level == .episodes ? "\(showTitle), \(title)" : title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // Seznam dílů: vpravo zavřít celé okno (řadu jde upravit podržením hlavičky).
            if level == .episodes {
                ToolbarItem(placement: .topBarTrailing) { SCCCloseButton() }
            }
        }
        .sheet(item: $editing) { target in
            NavigationStack { SCCMediaEditView(mediaID: target.id) }
                .presentationBackground { GlassSheetBackground(url: nil) }
        }
        .task {
            do { children = try await SCCAccount.shared.children(of: parentID) }
            catch { self.error = error.localizedDescription }
        }
    }

    @ViewBuilder
    private func destination(_ child: SCCAccount.Child) -> some View {
        if level == .episodes && mode == .edit {
            SCCMediaEditView(mediaID: child.id, embedded: true, onSaved: onSaved)
        } else if level == .seasons {
            SCCChildrenList(parentID: child.id, title: seasonName(child), showTitle: showTitle,
                            level: .episodes, mode: mode, header: child, onSaved: onSaved)
        } else {
            let terms = [showTitle + String(format: " S%02dE%02d", child.season ?? 0, child.episode ?? 0)]
            if mode == .saved {
                SCCSavedStreamsView(mediaID: child.id, title: "\(title) · \(episodeName(child))", terms: terms)
            } else {
                SCCStreamSearchView(mediaID: child.id, title: "\(title) · \(episodeName(child))", terms: terms)
            }
        }
    }

    /// Řádek jako seznam dílů v aplikaci TV: náhled, „DÍL 1“, název a kulaté tlačítko.
    @ViewBuilder
    private func row(_ child: SCCAccount.Child) -> some View {
        HStack(spacing: 14) {
            if level == .seasons {
                thumb(child.poster, width: 56, ratio: 2 / 3, corner: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(seasonName(child)).font(.fuzeRowTitle)
                    Text(countText(child.count)).font(.fuzeSubtitle).foregroundStyle(.secondary)
                }
            } else {
                thumb(child.thumb, width: 128, ratio: 16 / 9, corner: 10)
                VStack(alignment: .leading, spacing: 3) {
                    Text("DÍL \(child.episode ?? 0)").font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                    Text(child.title ?? String(format: "S%02dE%02d", child.season ?? 0, child.episode ?? 0))
                        .font(.fuzeCardTitle).lineLimit(2)
                    if mode != .edit {
                        Text(child.streams == 0 ? "bez streamů" : "streamů \(child.streams)")
                            .font(.fuzeMeta).foregroundStyle(child.streams == 0 ? .orange : .secondary)
                    }
                }
            }
            Spacer(minLength: 4)
            SCCCircleIcon(symbol: "chevron.right")
        }
        .contentShape(.rect)
    }

    /// Hlavička: plakát, nadpis a podtitulek; u úprav se šipkou (vede do editoru).
    private func headerRow(poster: URL?, title: String, subtitle: String, link: Bool) -> some View {
        HStack(spacing: 14) {
            thumb(poster, width: 56, ratio: 2 / 3, corner: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.fuzeRowTitle)
                Text(subtitle).font(.fuzeSubtitle).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if link { SCCCircleIcon(symbol: "chevron.right") }
        }
        .padding(.vertical, 4)
        .contentShape(.rect)
    }

    private func thumb(_ url: URL?, width: CGFloat, ratio: CGFloat, corner: CGFloat) -> some View {
        Color.clear
            .frame(width: width, height: width / ratio)
            .overlay { RemoteImage(url: url, symbol: "tv") }
            .clipShape(.rect(cornerRadius: corner, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous).stroke(.white.opacity(0.15)))
    }

    private func countText(_ count: Int?) -> String {
        guard let count else { return " " }
        return count == 1 ? "1 díl" : count < 5 ? "\(count) díly" : "\(count) dílů"
    }

    private func seasonName(_ child: SCCAccount.Child) -> String {
        child.season.map { $0 == 0 ? "Speciály" : "\($0). řada" } ?? (child.title ?? "Řada")
    }

    private func episodeName(_ child: SCCAccount.Child) -> String {
        let code = String(format: "S%02dE%02d", child.season ?? 0, child.episode ?? 0)
        return child.title.map { "\(code) \($0)" } ?? code
    }
}

/// Ruční hledání streamů jako v iOS-SCC: Webshare, Fastshare a Hellspy, výběr souborů,
/// analýza na serveru a uložení vybraných. Vzhled jako okno zdrojů (StreamsView).
struct SCCStreamSearchView: View {
    let mediaID: String
    let title: String
    /// Dotazy pro Hellspy (hledá se přímo z telefonu; sdílená IP serveru narážela na limit).
    let terms: [String]

    @AppStorage("sccStreamProvider") private var providerRaw = SCCAccount.Provider.webshare.rawValue
    @State private var query = ""
    @State private var results: [SCCAccount.FileResult] = []
    @State private var saved = Set<String>()
    @State private var selected = Set<String>()
    @State private var loading = false
    @State private var error: String?
    @State private var manual = false
    @State private var reviewing = false
    @FocusState private var searchFocused: Bool
    @State private var searching = false
    @State private var needsLogin = false
    @State private var loginShown = false
    @State private var loginName = ""
    @State private var loginPassword = ""

    private func closeSearch() {
        searchFocused = false
        withAnimation(.snappy(duration: 0.25)) { searching = false }
        let wasManual = manual
        query = ""
        if wasManual { Task { await load() } }
    }

    private var provider: SCCAccount.Provider { SCCAccount.Provider(rawValue: providerRaw) ?? .webshare }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.vertical, 6)
                }
                if needsLogin, !loading {
                    Button {
                        loginShown = true
                    } label: {
                        Text("Přihlásit k \(provider.title)")
                            .font(.fuzeCardTitle)
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(.white, in: .rect(cornerRadius: 13))
                    }
                    .buttonStyle(.plain)
                    Text("Přihlášení z doplňku propadlo. Server se přihlásí tvým jménem a heslem, heslo neukládá. Natrvalo to spraví nové nastavení doplňku Stream Cinema.")
                        .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.vertical, 6)
                }
                if loading {
                    ForEach(0..<5, id: \.self) { _ in SCCFileCard.placeholder }
                } else {
                    ForEach(results) { result in
                        Button {
                            guard !saved.contains(result.id) else { return }
                            if selected.contains(result.id) { selected.remove(result.id) } else { selected.insert(result.id) }
                        } label: {
                            SCCFileCard(result: result, saved: saved.contains(result.id),
                                        selected: selected.contains(result.id))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal)
            .padding(.bottom, selected.isEmpty ? 24 : 90)
        }
        .scrollDismissesKeyboard(.immediately)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 10) {
                SegmentedCapsule(options: SCCAccount.Provider.allCases, title: \.title,
                                 selection: Binding(get: { provider }, set: { providerRaw = $0.rawValue }))
                if searching {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Vlastní dotaz", text: $query)
                        .focused($searchFocused)
                        .submitLabel(.search)
                        .autocorrectionDisabled()
                        .onSubmit { Task { await load() } }
                    // Křížek vyhledávání zavře a vrátí chytré hledání.
                    Button { closeSearch() } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Zavřít hledání")
                }
                .padding(.horizontal, 14)
                .frame(height: 42)
                .glassEffect(.regular, in: .capsule)
                .overlay(Capsule().stroke(.white.opacity(0.18)))
                .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 10)
        }
        .overlay {
            if !loading && results.isEmpty && error == nil && !needsLogin {
                ContentUnavailableView(manual ? "Nic nenalezeno" : "Žádné soubory", systemImage: "magnifyingglass",
                                       description: Text("Zkus vlastní dotaz nebo jiný zdroj."))
            }
        }
        .containerBackground(.clear, for: .navigation)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !searching {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Hledat", systemImage: "magnifyingglass") {
                        withAnimation(.snappy(duration: 0.25)) { searching = true }
                        searchFocused = true
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) { SCCCloseButton() }
        }
        .onChange(of: providerRaw) { Task { await load() } }
        .alert("Přihlásit k \(provider.title)", isPresented: $loginShown) {
            TextField("Uživatelské jméno", text: $loginName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField("Heslo", text: $loginPassword)
            Button("Přihlásit") { Task { await providerLogin() } }
            Button("Zrušit", role: .cancel) { loginPassword = "" }
        }
        .refreshable { await load() }
        .task { if results.isEmpty { await load() } }
        .safeAreaInset(edge: .bottom) {
            if !selected.isEmpty {
                Button {
                    reviewing = true
                } label: {
                    Text("Analyzovat vybrané (\(selected.count))")
                        .font(.fuzeCardTitle)
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(.white, in: .rect(cornerRadius: 13))
                }
                .buttonStyle(.plain)
                .padding()
            }
        }
        .navigationDestination(isPresented: $reviewing) {
            SCCStreamReviewView(provider: provider, mediaID: mediaID, title: title,
                                files: results.filter { selected.contains($0.id) }) {
                selected = []
                Task { saved = await SCCAccount.shared.savedIdents(provider, mediaID: mediaID) }
            }
        }
    }

    private func providerLogin() async {
        let provider = provider
        loading = true
        defer { loginPassword = "" }
        do {
            try await SCCAccount.shared.login(provider, username: loginName, password: loginPassword)
            needsLogin = false
            await load()
        } catch {
            loading = false
            self.error = error.localizedDescription
        }
    }

    private func load() async {
        let provider = provider
        loading = true
        error = nil
        needsLogin = false
        selected = []
        defer { loading = false }
        do {
            let trimmed = query.trimmingCharacters(in: .whitespaces)
            manual = !trimmed.isEmpty
            async let savedIdents = SCCAccount.shared.savedIdents(provider, mediaID: mediaID)
            if provider == .hellspy {
                results = try await HellspySearch.search(manual ? [trimmed] : terms, filterBy: manual ? nil : terms.first)
            } else {
                try await SCCAccount.shared.prepare(provider)
                results = manual
                    // Vlastní dotaz: od největších souborů.
                    ? try await SCCAccount.shared.search(provider, query: trimmed).sorted { ($0.size ?? 0) > ($1.size ?? 0) }
                    : try await SCCAccount.shared.smartSearch(provider, mediaID: mediaID).results
            }
            saved = await savedIdents
        } catch {
            guard !Task.isCancelled else { return }
            results = []
            self.error = error.localizedDescription
            let text = error.localizedDescription
            needsLogin = provider != .hellspy
                && (text.contains("neplatí") || text.contains("nemá přihlášení") || text.contains("Nepřihlášen")
                    || text.contains("login-addon") || text.contains("neumí přihlášení"))
        }
    }
}

/// Hellspy hledání přímo z telefonu (veřejné API bez účtu). Dotazy jdou postupně, ne naráz,
/// a po HTTP 429 se Hellspy chvíli nevolá.
enum HellspySearch {
    private static let base = "https://api.hellspy.to/gw/"
    @MainActor private static var blockedUntil: Date?

    @MainActor
    static func search(_ terms: [String], filterBy title: String?) async throws -> [SCCAccount.FileResult] {
        if let until = blockedUntil, until > Date() {
            throw SCCAccount.Failure(message: "Hellspy omezuje dotazy, zkus to za \(Int(until.timeIntervalSinceNow / 60) + 1) min")
        }
        var seen = Set<String>()
        var out: [SCCAccount.FileResult] = []
        var firstError: Error?
        for term in terms {
            do {
                for item in try await page(term) where seen.insert(item.id).inserted { out.append(item) }
            } catch {
                firstError = firstError ?? error
                if blockedUntil != nil { break }
            }
        }
        if out.isEmpty, let firstError { throw firstError }
        if let title {
            let words = normalized(title).split(separator: " ").filter { $0.count > 1 }
            out = out.filter { item in
                let name = normalized(item.name)
                return words.allSatisfy { name.contains($0) }
            }
        }
        let unwanted = [".avi", ".wmv", ".flv", ".mpg", ".mpeg", ".3gp", ".rmvb", ".vob"]
        return out.filter { item in !unwanted.contains { item.name.lowercased().hasSuffix($0) } }
            .sorted { ($0.size ?? 0) > ($1.size ?? 0) }
    }

    @MainActor
    private static func page(_ term: String) async throws -> [SCCAccount.FileResult] {
        var components = URLComponents(string: base + "search")!
        components.queryItems = [URLQueryItem(name: "query", value: term),
                                 URLQueryItem(name: "limit", value: "64"), URLQueryItem(name: "offset", value: "0")]
        var request = URLRequest(url: components.url!, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 429 {
            blockedUntil = Date().addingTimeInterval(5 * 60)
            throw SCCAccount.Failure(message: "Hellspy omezuje dotazy (HTTP 429), zkus to za pár minut")
        }
        guard (200..<300).contains(status) else { throw SCCAccount.Failure(message: "Hellspy odpověděl chybou \(status).") }
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let items = root?["items"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            guard item["objectType"] as? String == "GWSearchVideo",
                  let id = item["id"].map({ "\($0)" }), let hash = item["fileHash"] as? String, !hash.isEmpty else { return nil }
            let encode: (String) -> String = {
                $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? $0
            }
            return SCCAccount.FileResult([
                "ident": "\(id):\(hash)",
                "name": item["title"] as? String ?? "",
                "size": item["size"] ?? 0,
                "download_url": base + "video/\(encode(id))/\(encode(hash))/download",
            ])
        }
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .map { $0.isLetter || $0.isNumber ? $0 : " " }
            .reduce(into: "") { $0.append($1) }
    }
}

/// Karta souboru ve stylu karet zdrojů: kvalita vlevo, název, podrobnosti, výběr vpravo.
struct SCCFileCard: View {
    let result: SCCAccount.FileResult
    let saved: Bool
    let selected: Bool

    var body: some View {
        StreamRow(info: StreamRowInfo(file: result, saved: saved), selected: selected, dimmed: saved) {
            if saved {
                // Už v databázi: zelená fajfka v kulatém tlačítku jako po uložení streamu.
                SCCCircleIcon(symbol: "checkmark", tint: .green)
                    .accessibilityLabel("Už v databázi")
            } else {
                SCCCircleIcon(symbol: selected ? "checkmark" : "plus", selected: selected)
            }
        }
    }

    static var placeholder: some View { StreamRowPlaceholder() }
}

/// Analýza vybraných souborů a uložení zvolených streamů. Karty jako uložené zdroje.
/// Webshare a Fastshare analyzuje server; Hellspy se stahuje v telefonu a server dostane jen začátek souboru.
struct SCCStreamReviewView: View {
    @Environment(AddonStore.self) private var store
    let provider: SCCAccount.Provider
    let mediaID: String
    let title: String
    let files: [SCCAccount.FileResult]
    var onSaved: () -> Void

    struct Candidate: Identifiable {
        let id: String
        let name: String
        let size: Int64?
        var status = "analyzing"    // analyzing / would_add / skipped / failed
        var reason: String?
        var score: Int?
        var info: SCCStreamInfo
        var fileInfo: [String: Any]?
    }

    @State private var phase = "Analyzuji…"
    @State private var candidates: [Candidate] = []
    @State private var selected = Set<String>()
    @State private var runID: String?
    @State private var finished = false
    @State private var running = false
    @State private var saving = false
    @State private var saved: Int?
    @State private var error: String?
    /// Díl seriálu a uložené soubory mají v názvu označení dílu → jde doplnit další díly řady.
    @State private var isEpisode = false
    @State private var savedFiles: [SCCAccount.FileResult] = []
    @State private var filling = false

    private var local: Bool { provider == .hellspy }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    if running { ProgressView() }
                    else if saved != nil { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                    else if error != nil { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    Text(error ?? phase).font(.fuzeSubtitle)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
                ForEach(candidates) { candidate in
                    Button { toggle(candidate) } label: { card(candidate) }
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 90)
        }
        .containerBackground(.clear, for: .navigation)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            if finished, saved == nil, !running, candidates.contains(where: { $0.status == "would_add" }) {
                Button {
                    Task { await save() }
                } label: {
                    HStack {
                        if saving { ProgressView().tint(.black) }
                        Text(selected.isEmpty ? "Nic není vybráno" : "Uložit vybrané (\(selected.count))")
                    }
                    .font(.fuzeCardTitle)
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(.white, in: .rect(cornerRadius: 13))
                }
                .buttonStyle(.plain)
                .disabled(selected.isEmpty || saving)
                .padding()
            } else if saved != nil, isEpisode, !savedFiles.isEmpty {
                Button {
                    filling = true
                } label: {
                    Label("Doplnit stejné vydání do dalších dílů řady", systemImage: "rectangle.stack.badge.plus")
                        .font(.fuzeCardTitle)
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(.white, in: .rect(cornerRadius: 13))
                }
                .buttonStyle(.plain)
                .padding()
            }
        }
        .navigationDestination(isPresented: $filling) {
            SCCSeasonFillView(provider: provider, mediaID: mediaID, title: title, sources: savedFiles)
        }
        .task { if candidates.isEmpty && !running { await run() } }
        .task {
            guard files.contains(where: { EpisodeMatcher.token(in: $0.name) != nil }) else { return }
            let context = try? await SCCAccount.shared.episodeContext(mediaID)
            isEpisode = context != nil
        }
    }

    private func toggle(_ candidate: Candidate) {
        guard candidate.status == "would_add", finished, saved == nil else { return }
        if selected.contains(candidate.id) { selected.remove(candidate.id) } else { selected.insert(candidate.id) }
    }

    // MARK: Karta (stejná jako uložené streamy)

    private func card(_ candidate: Candidate) -> some View {
        let isSelected = selected.contains(candidate.id)
        var info = candidate.info
        info.score = candidate.score
        if info.provider == nil { info.provider = provider.rawValue }
        let failed = candidate.status == "failed"
        return SCCStreamCard(info: info, selected: isSelected,
                             dimmed: failed || candidate.status == "skipped",
                             notes: candidate.reason.map { [($0, failed ? Color.red : Color.secondary)] } ?? []) {
            Group {
                switch candidate.status {
                case "analyzing":
                    ProgressView().frame(width: 40, height: 40)
                case "would_add":
                    SCCCircleIcon(symbol: saved != nil && isSelected ? "checkmark" : isSelected ? "checkmark" : "plus",
                                  selected: isSelected && saved == nil,
                                  tint: saved != nil && isSelected ? .green : nil)
                case "skipped":
                    SCCCircleIcon(symbol: "checkmark.circle.fill", tint: .green)
                default:
                    SCCCircleIcon(symbol: "xmark", tint: .red)
                }
            }
        }
    }

    // MARK: Analýza

    private func run() async {
        running = true
        error = nil
        candidates = files.map { Candidate(id: $0.id, name: $0.name, size: $0.size,
                                           info: SCCStreamInfo(name: $0.name, size: $0.size)) }
        defer { running = false; finished = true }
        if local { await runLocal() } else { await runServer() }
        let ready = candidates.filter { $0.status == "would_add" }.count
        if error == nil {
            phase = ready == 0 ? "Žádný soubor nejde uložit." : "Hotovo – k uložení \(ready). Vyber, co uložit."
        }
    }

    private func runServer() async {
        do {
            try await SCCAccount.shared.prepare(provider)
            for try await event in SCCAccount.shared.analyze(provider, mediaID: mediaID, files: files) {
                let raw = event.raw
                switch event.step {
                case "analyzing":
                    phase = "Analyzuji \(raw["idx"] as? Int ?? 0). z \(raw["total"] as? Int ?? files.count)…"
                case "result":
                    guard let ident = raw["ident"] as? String,
                          let index = candidates.firstIndex(where: { $0.id == ident }) else { break }
                    let status = raw["status"] as? String ?? "failed"
                    candidates[index].status = status
                    candidates[index].score = (raw["score"] as? NSNumber)?.intValue
                    if status == "would_add" {
                        candidates[index].info.apply(analysis: raw)
                        let warnings = ([raw["warn"] as? String] + (raw["warnings"] as? [String] ?? []).map { Optional($0) })
                            .compactMap { $0 }.filter { !$0.isEmpty }
                        if !warnings.isEmpty { candidates[index].reason = warnings.joined(separator: "; ") }
                        selected.insert(ident)
                    } else {
                        candidates[index].reason = Self.reason(raw["reason"] as? String)
                    }
                case "done":
                    runID = raw["run_id"] as? String
                case "error":
                    error = event.message ?? "Neznámá chyba"
                default:
                    if let message = event.message { phase = message }
                }
            }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
        for index in candidates.indices where candidates[index].status == "analyzing" {
            candidates[index].status = "failed"
            candidates[index].reason = "Analýza nedoběhla."
        }
    }

    private func runLocal() async {
        let saved = await SCCAccount.shared.savedIdents(provider, mediaID: mediaID)
        for (number, file) in files.enumerated() {
            guard let index = candidates.firstIndex(where: { $0.id == file.id }) else { continue }
            phase = "Analyzuji \(number + 1). z \(files.count)…"
            if saved.contains(file.id) {
                candidates[index].status = "skipped"
                candidates[index].reason = "Stream už je uložen."
                continue
            }
            do {
                let info = try await SCCAccount.shared.analyzeHead(of: file)
                candidates[index].fileInfo = info
                candidates[index].score = SCCAccount.analysisScore(info)
                candidates[index].status = "would_add"
                candidates[index].info.apply(analysis: info)
                selected.insert(file.id)
            } catch {
                candidates[index].status = "failed"
                candidates[index].reason = Self.reason(error.localizedDescription)
            }
        }
    }

    /// Srozumitelný důvod místo technické hlášky.
    static func reason(_ raw: String?) -> String? {
        guard let raw else { return nil }
        if raw.contains("File not found") { return "Soubor už na Webshare není (smazaný nebo zablokovaný)." }
        if raw.contains("429") { return "Poskytovatel omezuje stahování (HTTP 429), zkus to za pár minut." }
        if raw.contains("stream už je uložen") { return "Stream už je uložen." }
        return raw.replacingOccurrences(of: "analýza selhala: ", with: "Analýza selhala: ")
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            var count = 0
            if local {
                for candidate in candidates where selected.contains(candidate.id) {
                    guard let file = files.first(where: { $0.id == candidate.id }), let info = candidate.fileInfo else { continue }
                    try await SCCAccount.shared.addStream(provider, mediaID: mediaID, file: file, fileInfo: info)
                    count += 1
                }
            } else {
                guard let runID else { throw SCCAccount.Failure(message: "Výsledky analýzy vypršely, spusť ji znovu.") }
                count = try await SCCAccount.shared.commit(provider, runID: runID, idents: Array(selected))
            }
            saved = count
            savedFiles = files.filter { selected.contains($0.id) && EpisodeMatcher.token(in: $0.name) != nil }
            phase = count == 1 ? "Uložen 1 stream." : "Uloženo \(count) streamů."
            onSaved()
            CatalogCache.clear()
            Task { await store.reload() }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Doplnění stejného vydání do dalších dílů řady: podle názvu právě uloženého souboru
/// (`…S01E03…`) najde soubory ostatních dílů (`…S01E04…`) se stejným názvem seriálu,
/// rozlišením, skupinou a vydáním, nechá je analyzovat (server ověří i délku a jazyky
/// proti dílu) a vybrané uloží. Nic se neuloží bez potvrzení. Díl jde rozbalit a vidět
/// jednotlivé soubory s výsledkem analýzy; vybírat jde celý díl i jednotlivé soubory.
struct SCCSeasonFillView: View {
    @Environment(AddonStore.self) private var store
    let provider: SCCAccount.Provider
    /// Díl, ke kterému se streamy právě uložily.
    let mediaID: String
    let title: String
    /// Uložené soubory (vzor vydání).
    let sources: [SCCAccount.FileResult]

    enum Status { case waiting, searching, notFound, analyzing, ready, nothing, failed, saved }

    /// Nalezený soubor dílu a výsledek jeho analýzy.
    struct Candidate: Identifiable {
        let file: SCCAccount.FileResult
        var id: String { file.id }
        var status = "analyzing"    // analyzing / would_add / skipped / failed
        var reason: String?
        var score: Int?
        var info: SCCStreamInfo
        var fileInfo: [String: Any]?   // Hellspy: výsledek analýzy v telefonu
        var selected = false

        init(_ file: SCCAccount.FileResult) {
            self.file = file
            info = SCCStreamInfo(name: file.name, size: file.size)
        }
    }

    struct Row: Identifiable {
        let id: String              // media ID dílu
        let episode: Int
        let title: String?
        var status: Status = .waiting
        var candidates: [Candidate] = []
        var runID: String?
        var note: String?
        var expanded = false

        var ready: [Candidate] { candidates.filter { $0.status == "would_add" } }
        var chosen: [Candidate] { ready.filter(\.selected) }
    }

    @State private var rows: [Row] = []
    @State private var phase = "Načítám díly řady…"
    @State private var running = false
    @State private var finished = false
    @State private var saving = false
    @State private var savedCount: Int?
    @State private var error: String?

    private var local: Bool { provider == .hellspy }
    private var toSave: [Row] { rows.filter { $0.status == .ready && !$0.chosen.isEmpty } }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    if running { ProgressView() }
                    else if savedCount != nil { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                    else if error != nil { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    Text(error ?? phase).font(.fuzeSubtitle)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 4)
                ForEach(rows) { row in
                    section(row)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 90)
        }
        .containerBackground(.clear, for: .navigation)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            if finished, savedCount == nil, rows.contains(where: { $0.status == .ready }) {
                Button {
                    Task { await save() }
                } label: {
                    HStack {
                        if saving { ProgressView().tint(.black) }
                        Text(saveTitle)
                    }
                    .font(.fuzeCardTitle)
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(.white, in: .rect(cornerRadius: 13))
                }
                .buttonStyle(.plain)
                .disabled(toSave.isEmpty || saving)
                .padding()
            }
        }
        .task { if rows.isEmpty && !running { await run() } }
    }

    private var saveTitle: String {
        guard !toSave.isEmpty else { return "Nic není vybráno" }
        let streams = toSave.reduce(0) { $0 + $1.chosen.count }
        return "Uložit \(streams) \(streams == 1 ? "stream" : streams < 5 ? "streamy" : "streamů") do \(toSave.count) dílů"
    }

    // MARK: Díl (rozbalovací)

    private func section(_ row: Row) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Button { toggleExpanded(row) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.bold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(row.expanded ? 90 : 0))
                            .opacity(row.candidates.isEmpty ? 0 : 1)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Díl \(row.episode)" + (row.title.map { " · \($0)" } ?? ""))
                                .font(.fuzeCardTitle)
                                .lineLimit(1)
                            Text(summary(row))
                                .font(.fuzeMeta)
                                .foregroundStyle(row.status == .failed ? Color.red : Color.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(row.candidates.isEmpty)
                Button { toggleRow(row) } label: { icon(row) }
                    .buttonStyle(.plain)
                    .disabled(row.status != .ready || savedCount != nil)
            }
            .padding(12)
            .background(.white.opacity(row.status == .ready && !row.chosen.isEmpty ? 0.12 : 0.05), in: .rect(cornerRadius: 13))
            .opacity(row.status == .notFound || row.status == .nothing ? 0.6 : 1)

            if row.expanded {
                ForEach(row.candidates) { candidate in
                    Button { toggleCandidate(row, candidate) } label: { card(candidate, saved: row.status == .saved) }
                        .buttonStyle(.plain)
                }
                .padding(.leading, 12)
            }
        }
    }

    @ViewBuilder
    private func icon(_ row: Row) -> some View {
        switch row.status {
        case .waiting:
            SCCCircleIcon(symbol: "clock")
        case .searching, .analyzing:
            ProgressView().frame(width: 40, height: 40)
        case .ready:
            let all = row.chosen.count == row.ready.count
            SCCCircleIcon(symbol: row.chosen.isEmpty ? "plus" : all ? "checkmark" : "minus", selected: !row.chosen.isEmpty)
        case .saved:
            SCCCircleIcon(symbol: "checkmark", tint: .green)
        case .nothing, .notFound:
            SCCCircleIcon(symbol: "minus")
        case .failed:
            SCCCircleIcon(symbol: "xmark", tint: .red)
        }
    }

    /// Karta souboru – stejná jako při ručním přidání (kvalita, zvuk, titulky, skóre).
    private func card(_ candidate: Candidate, saved: Bool) -> some View {
        var info = candidate.info
        info.score = candidate.score
        if info.provider == nil { info.provider = provider.rawValue }
        let failed = candidate.status == "failed"
        return SCCStreamCard(info: info, selected: candidate.selected && !saved,
                             dimmed: failed || candidate.status == "skipped",
                             notes: candidate.reason.map { [($0, failed ? Color.red : Color.secondary)] } ?? []) {
            Group {
                switch candidate.status {
                case "analyzing":
                    ProgressView().frame(width: 40, height: 40)
                case "would_add":
                    SCCCircleIcon(symbol: candidate.selected ? "checkmark" : "plus",
                                  selected: candidate.selected && !saved,
                                  tint: saved && candidate.selected ? .green : nil)
                case "skipped":
                    SCCCircleIcon(symbol: "checkmark.circle.fill", tint: .green)
                default:
                    SCCCircleIcon(symbol: "xmark", tint: .red)
                }
            }
        }
    }

    private func summary(_ row: Row) -> String {
        if let note = row.note, row.status == .failed || row.candidates.isEmpty { return note }
        switch row.status {
        case .waiting: return "Čeká…"
        case .searching: return "Hledám…"
        case .analyzing: return "Analyzuji \(row.candidates.count) \(row.candidates.count == 1 ? "soubor" : "soubory")…"
        case .notFound: return row.note ?? "Stejné vydání nenalezeno."
        case .ready, .nothing, .saved, .failed:
            let ready = row.ready.count, total = row.candidates.count
            let files = total == 1 ? "soubor" : total < 5 ? "soubory" : "souborů"
            if row.status == .saved { return "Uloženo \(row.chosen.count) z \(total)." }
            if ready == 0 { return "\(total) \(files), nic neprošlo kontrolou" }
            return "Vybráno \(row.chosen.count) z \(ready) · nalezeno \(total) \(files)"
        }
    }

    private func toggleExpanded(_ row: Row) {
        guard let index = rows.firstIndex(where: { $0.id == row.id }) else { return }
        withAnimation(.snappy) { rows[index].expanded.toggle() }
    }

    /// Celý díl: když je něco vybráno, odznačí vše; jinak vybere všechny soubory k uložení.
    private func toggleRow(_ row: Row) {
        guard row.status == .ready, savedCount == nil, let index = rows.firstIndex(where: { $0.id == row.id }) else { return }
        let select = row.chosen.isEmpty
        for i in rows[index].candidates.indices where rows[index].candidates[i].status == "would_add" {
            rows[index].candidates[i].selected = select
        }
    }

    private func toggleCandidate(_ row: Row, _ candidate: Candidate) {
        guard candidate.status == "would_add", savedCount == nil, row.status == .ready,
              let index = rows.firstIndex(where: { $0.id == row.id }),
              let c = rows[index].candidates.firstIndex(where: { $0.id == candidate.id }) else { return }
        rows[index].candidates[c].selected.toggle()
    }

    // MARK: Hledání a analýza

    private func run() async {
        running = true
        defer { running = false; finished = true }
        let patterns = sources.compactMap { file in EpisodeMatcher.signature(file.name).map { (file, $0) } }
        guard !patterns.isEmpty else {
            error = "Z názvu souboru nejde poznat číslo dílu (např. S01E03)."
            return
        }
        do {
            guard let context = try await SCCAccount.shared.episodeContext(mediaID) else {
                error = "Titul není díl seriálu."
                return
            }
            let episodes = try await SCCAccount.shared.children(of: context.seasonID)
                .filter { $0.id != mediaID && $0.episode != nil }
                .sorted { ($0.episode ?? 0) < ($1.episode ?? 0) }
            rows = episodes.map { Row(id: $0.id, episode: $0.episode ?? 0, title: $0.title) }
            guard !rows.isEmpty else {
                phase = "Řada nemá další díly."
                return
            }
            if !local { try await SCCAccount.shared.prepare(provider) }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
            return
        }

        for index in rows.indices {
            guard !Task.isCancelled else { return }
            phase = "Díl \(rows[index].episode) – \(index + 1). z \(rows.count)…"
            await process(index, patterns: patterns)
        }
        let ready = rows.filter { $0.status == .ready }.count
        if error == nil {
            phase = ready == 0 ? "Pro další díly se nic nenašlo." : "Hotovo – připraveno \(ready) dílů. Vyber, co uložit."
        }
    }

    private func process(_ index: Int, patterns: [(SCCAccount.FileResult, EpisodeMatcher.Signature)]) async {
        let episode = rows[index].episode
        rows[index].status = .searching
        do {
            let saved = await SCCAccount.shared.savedIdents(provider, mediaID: rows[index].id)
            var matched: [SCCAccount.FileResult] = []
            var alreadySaved = false
            for (source, signature) in patterns {
                let query = EpisodeMatcher.searchQuery(signature, episode: episode, fallbackTitle: title)
                let results = local
                    ? try await HellspySearch.search([query], filterBy: nil)
                    : try await SCCAccount.shared.search(provider, query: query)
                let best = results
                    .filter { EpisodeMatcher.sizeFits($0.size, source: source.size) }
                    .compactMap { file in EpisodeMatcher.score(file.name, source: signature, episode: episode).map { (file, $0) } }
                    .max { $0.1 < $1.1 }?.0
                guard let best else { continue }
                if saved.contains(best.id) { alreadySaved = true; continue }
                if !matched.contains(best) { matched.append(best) }
            }
            guard !matched.isEmpty else {
                rows[index].status = alreadySaved ? .nothing : .notFound
                if alreadySaved { rows[index].note = "Stejné vydání už je uložené." }
                return
            }
            rows[index].candidates = matched.map(Candidate.init)
            rows[index].status = .analyzing
            if local { await analyzeLocal(index) } else { try await analyzeServer(index) }
        } catch {
            guard !Task.isCancelled else { return }
            rows[index].status = .failed
            rows[index].note = error.localizedDescription
        }
        for c in rows[index].candidates.indices where rows[index].candidates[c].status == "analyzing" {
            rows[index].candidates[c].status = "failed"
            rows[index].candidates[c].reason = "Analýza nedoběhla."
        }
    }

    private func analyzeServer(_ index: Int) async throws {
        let files = rows[index].candidates.map(\.file)
        for try await event in SCCAccount.shared.analyze(provider, mediaID: rows[index].id, files: files) {
            let raw = event.raw
            switch event.step {
            case "result":
                guard let ident = raw["ident"] as? String,
                      let c = rows[index].candidates.firstIndex(where: { $0.id == ident }) else { break }
                let status = raw["status"] as? String ?? "failed"
                rows[index].candidates[c].status = status
                rows[index].candidates[c].score = (raw["score"] as? NSNumber)?.intValue
                if status == "would_add" {
                    rows[index].candidates[c].info.apply(analysis: raw)
                    let warnings = ([raw["warn"] as? String] + (raw["warnings"] as? [String] ?? []).map { Optional($0) })
                        .compactMap { $0 }.filter { !$0.isEmpty }
                    if !warnings.isEmpty { rows[index].candidates[c].reason = warnings.joined(separator: "; ") }
                    rows[index].candidates[c].selected = true
                } else {
                    rows[index].candidates[c].reason = SCCStreamReviewView.reason(raw["reason"] as? String)
                }
            case "done":
                rows[index].runID = raw["run_id"] as? String
            case "error":
                throw SCCAccount.Failure(message: event.message ?? "Analýza selhala.")
            default:
                break
            }
        }
        rows[index].status = rows[index].ready.isEmpty ? .nothing : .ready
    }

    private func analyzeLocal(_ index: Int) async {
        for c in rows[index].candidates.indices {
            let file = rows[index].candidates[c].file
            do {
                let info = try await SCCAccount.shared.analyzeHead(of: file)
                rows[index].candidates[c].fileInfo = info
                rows[index].candidates[c].score = SCCAccount.analysisScore(info)
                rows[index].candidates[c].info.apply(analysis: info)
                rows[index].candidates[c].status = "would_add"
                rows[index].candidates[c].selected = true
            } catch {
                rows[index].candidates[c].status = "failed"
                rows[index].candidates[c].reason = SCCStreamReviewView.reason(error.localizedDescription)
            }
        }
        rows[index].status = rows[index].ready.isEmpty ? .nothing : .ready
    }

    // MARK: Uložení

    private func save() async {
        saving = true
        defer { saving = false }
        var total = 0
        for index in rows.indices where rows[index].status == .ready && !rows[index].chosen.isEmpty {
            do {
                if local {
                    for candidate in rows[index].chosen {
                        guard let info = candidate.fileInfo else { continue }
                        try await SCCAccount.shared.addStream(provider, mediaID: rows[index].id, file: candidate.file, fileInfo: info)
                        total += 1
                    }
                } else {
                    guard let runID = rows[index].runID else {
                        throw SCCAccount.Failure(message: "Výsledky analýzy vypršely, spusť ji znovu.")
                    }
                    total += try await SCCAccount.shared.commit(provider, runID: runID, idents: rows[index].chosen.map(\.id))
                }
                rows[index].status = .saved
            } catch {
                rows[index].status = .failed
                rows[index].note = error.localizedDescription
            }
        }
        savedCount = total
        phase = total == 1 ? "Uložen 1 stream." : "Uloženo \(total) streamů."
        CatalogCache.clear()
        Task { await store.reload() }
    }
}

/// Uložené streamy titulu: karty jako v okně zdrojů, úprava názvu, označení neplatného a smazání (admin).
struct SCCSavedStreamsView: View {
    @Environment(AddonStore.self) private var store
    let mediaID: String
    let title: String
    let terms: [String]

    @State private var account = SCCAccount.shared
    @State private var streams: [SCCAccount.SavedStream]?
    @State private var error: String?
    @State private var renaming: SCCAccount.SavedStream?
    @State private var newName = ""
    @State private var deleting: SCCAccount.SavedStream?
    @State private var adding = false
    @State private var selectedID: String?
    @State private var filter: String?

    private var providers: [String] {
        var seen = Set<String>()
        return (streams ?? []).map(\.provider).filter { seen.insert($0).inserted }.sorted()
    }

    private var shownProviders: [String?] {
        if let filter, providers.contains(filter) { return [filter] }
        return providers.map(Optional.some)
    }

    static func providerName(_ provider: String) -> String {
        ["webshare": "Webshare", "fastshare": "Fastshare", "hellspy": "Hellspy"][provider] ?? provider.capitalized
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.vertical, 6)
                }
                if let streams {
                    ForEach(shownProviders, id: \.self) { provider in
                        if filter == nil, providers.count > 1, let provider {
                            Text(Self.providerName(provider))
                                .fuzeGroupLabel()
                                .padding(.horizontal, 10)
                                .padding(.top, 18)
                                .padding(.bottom, 2)
                        }
                        ForEach(streams.filter { $0.provider == provider }) { stream in
                            streamRow(stream)
                        }
                    }
                } else if error == nil {
                    ForEach(0..<3, id: \.self) { _ in SCCFileCard.placeholder }
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 24)
        }
        .overlay {
            if streams?.isEmpty == true {
                ContentUnavailableView {
                    Label("Žádné streamy", systemImage: "film.stack")
                } description: {
                    Text("Titul zatím nemá uložený žádný stream.")
                } actions: {
                    Button("Přidat streamy") { adding = true }
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if providers.count > 1 {
                SegmentedCapsule(options: [nil] + providers.map(Optional.some),
                                 title: { $0.map(Self.providerName) ?? "Vše" },
                                 selection: $filter)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
            }
        }
        .containerBackground(.clear, for: .navigation)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Přidat streamy", systemImage: "plus") { adding = true }
            }
            ToolbarItem(placement: .topBarTrailing) { SCCCloseButton() }
        }
        .navigationDestination(isPresented: $adding) {
            SCCStreamSearchView(mediaID: mediaID, title: title, terms: terms)
        }
        .onChange(of: adding) { _, new in if !new { Task { await load() } } }
        .refreshable { await load() }
        .task { if streams == nil { await load() } }
        .alert("Přejmenovat stream", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Název", text: $newName)
            Button("Uložit") {
                if let stream = renaming { Task { await change(stream, ["name": newName]) } }
            }
            Button("Zrušit", role: .cancel) {}
        }
        .confirmationDialog("Smazat stream?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { stream in
            Button("Smazat", role: .destructive) { Task { await delete(stream) } }
        } message: { stream in
            Text(stream.name)
        }
    }

    @ViewBuilder
    private func actions(_ stream: SCCAccount.SavedStream) -> some View {
        Button {
            newName = stream.name
            renaming = stream
        } label: { Label("Přejmenovat", systemImage: "pencil") }
        Button {
            Task { await change(stream, ["validated": !stream.validated]) }
        } label: {
            stream.validated
                ? Label("Označit jako nefunkční", systemImage: "eye.slash")
                : Label("Označit jako funkční", systemImage: "checkmark.circle")
        }
        if account.can(.admin) {
            Button(role: .destructive) { deleting = stream } label: { Label("Smazat", systemImage: "trash") }
        }
    }

    private func select(_ id: String) {
        withAnimation(.snappy(duration: 0.2)) { selectedID = id }
    }

    private func streamRow(_ stream: SCCAccount.SavedStream) -> some View {
        // Klepnutí, „…“ i podržení stream označí; „…“ a podržení otevřou nabídku úprav.
        SCCSavedStreamCard(stream: stream, selected: selectedID == stream.id) {
            actions(stream).onAppear { select(stream.id) }
        }
        .onTapGesture { select(stream.id) }
        .contextMenu { actions(stream).onAppear { select(stream.id) } }
    }

    private func load() async {
        do {
            streams = try await account.streams(mediaID: mediaID)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func change(_ stream: SCCAccount.SavedStream, _ fields: [String: Any]) async {
        do {
            try await account.updateStream(stream.id, fields: fields)
            await load()
            refreshHome()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func delete(_ stream: SCCAccount.SavedStream) async {
        do {
            try await account.deleteStream(stream.id)
            streams?.removeAll { $0.id == stream.id }
            refreshHome()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func refreshHome() {
        CatalogCache.clear()
        Task { await store.reload() }
    }
}

/// Údaje streamu pro kartu – z databáze, ze serverové analýzy i z analýzy v telefonu.
struct SCCStreamInfo {
    var name: String
    var size: Int64?
    var provider: String?
    var score: Int?
    var width: Int?
    var height: Int?
    var codec: String?
    var hdr: String?
    var audio: [(language: String?, codec: String?, channels: String?)] = []
    var subtitles: [String?] = []
    var duration: Double?

    private static func int(_ value: Any?) -> Int? {
        (value as? NSNumber)?.intValue ?? (value as? String).flatMap { Int($0.prefix { $0.isNumber }) }
    }
    private static func text(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        let string = "\(value)"
        return string.isEmpty ? nil : string
    }

    init(name: String, size: Int64?) {
        self.name = name
        self.size = size
    }

    init(_ stream: SCCAccount.SavedStream) {
        name = stream.name
        size = stream.size
        provider = stream.provider
        score = stream.score
        width = stream.width
        height = stream.height
        codec = stream.codec
        hdr = stream.hdr
        audio = stream.audio
        subtitles = stream.subtitles
        duration = stream.duration
    }

    /// Výsledek analýzy: serverová událost (`video`, `audio`, `subtitles`) i MediaInfo z telefonu.
    mutating func apply(analysis raw: [String: Any]) {
        let video = raw["video"] as? [String: Any] ?? [:]
        width = Self.int(video["width"])
        height = Self.int(video["height"])
        codec = Self.text(video["codec"] ?? video["format"])
        hdr = Self.text(video["hdr"])
        duration = (video["duration"] as? NSNumber)?.doubleValue ?? (raw["length"] as? NSNumber)?.doubleValue
            ?? Double(Self.text(video["duration"]) ?? "")
        if let tracks = raw["audio"] as? [[String: Any]] {
            audio = tracks.map { (Self.text($0["language"]), Self.text($0["codec"] ?? $0["format"]), Self.text($0["channels"])) }
        } else if let languages = raw["audio_langs"] as? [Any] {
            audio = languages.map { (Self.text($0), nil, nil) }
        }
        subtitles = (raw["subtitles"] as? [Any] ?? []).map { item in
            (item as? [String: Any]).flatMap { Self.text($0["language"]) } ?? Self.text(item)
        }
    }
}

/// Karta streamu ve stylu karet zdrojů: kvalita vlevo, název souboru a pod ním řádky jako v doplňku
/// (▣ obraz, ♫ zvuk, ◈ velikost a délka, ⚑ jazyky), vpravo tlačítko.
struct SCCStreamCard<Trailing: View>: View {
    let info: SCCStreamInfo
    var selected = false
    var dimmed = false
    /// Zelená pečeť u služby: stream je ověřený (funkční).
    var verified = false
    var notes: [(text: String, color: Color)] = []
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        StreamRow(info: StreamRowInfo(info, verified: verified), selected: selected, dimmed: dimmed, notes: notes,
                  trailing: trailing)
    }
}

/// Kulaté tlačítko karty se světlým rámečkem (bílé, když je karta vybraná).
struct SCCCircleIcon: View {
    let symbol: String
    var selected = false
    var tint: Color? = nil

    var body: some View {
        Image(systemName: symbol)
            .font(.subheadline.weight(.bold))
            .foregroundStyle(tint ?? (selected ? .black : .white))
            .frame(width: 40, height: 40)
            .background(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.white.opacity(0.14)), in: .circle)
            .overlay(Circle().stroke(.white.opacity(0.35)))
            .contentShape(.circle)
    }
}

/// Uložený stream: karta s nabídkou úprav v tlačítku „…“.
struct SCCSavedStreamCard<Actions: View>: View {
    let stream: SCCAccount.SavedStream
    var selected = false
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        SCCStreamCard(info: SCCStreamInfo(stream), selected: selected, dimmed: !stream.validated, verified: stream.validated,
                      notes: stream.validated ? [] : [("Označeno jako nefunkční – v doplňku se nezobrazuje", .orange)]) {
            Menu {
                actions()
            } label: {
                SCCCircleIcon(symbol: "ellipsis", selected: selected)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .accessibilityLabel("Upravit stream")
        }
    }
}

/// Údržba databáze pro admina (Nastavení → Účty → Stream Cinema).
struct SCCMaintenanceSection: View {
    @State private var stats: [String: Int]?
    @State private var recalculating = false
    @State private var message: String?
    @State private var confirmRecalc = false

    var body: some View {
        Section {
            if let stats {
                LabeledContent("Filmy", value: "\(stats["movies"] ?? 0)")
                LabeledContent("Seriály", value: "\(stats["tvshows"] ?? 0) · \(stats["episodes"] ?? 0) dílů")
                LabeledContent("Streamy", value: "\(stats["streams"] ?? 0)")
            } else {
                HStack { Text("Načítám…").foregroundStyle(.secondary); Spacer(); ProgressView() }
            }
            NavigationLink {
                SCCCheckStreamsView(mediaID: nil, title: "Kontrola streamů")
            } label: {
                Label("Zkontrolovat streamy", systemImage: "checkmark.shield")
            }
            Button {
                confirmRecalc = true
            } label: {
                HStack {
                    Label("Přepočítat údaje o streamech", systemImage: "arrow.triangle.2.circlepath")
                    if recalculating { Spacer(); ProgressView() }
                }
            }
            .disabled(recalculating)
            .confirmationDialog("Přepočítat údaje o streamech u všech titulů?", isPresented: $confirmRecalc,
                                titleVisibility: .visible) {
                Button("Přepočítat") { Task { await recalc() } }
            } message: {
                Text("Kvality, jazyky a datum posledního streamu v katalogu. U velké databáze to chvíli trvá.")
            }
        } header: {
            Text("Údržba")
        } footer: {
            Text(message ?? "Kontrola najde streamy, jejichž soubor už u služby není, a označí je jako nefunkční.")
        }
        .task { stats = try? await SCCAccount.shared.stats() }
    }

    private func recalc() async {
        recalculating = true
        defer { recalculating = false }
        do {
            try await SCCAccount.shared.recalc()
            message = "Přepočítáno."
        } catch {
            message = error.localizedDescription
        }
    }
}

/// Kontrola streamů u Webshare, Fastshare a Hellspy: chybějící soubory se označí jako nefunkční.
struct SCCCheckStreamsView: View {
    @Environment(AddonStore.self) private var store
    let mediaID: String?
    let title: String

    struct Row: Identifiable {
        let id: SCCAccount.Provider
        var status = "čeká"
        var progress: Double?
        var done = false
        var failed = false
    }

    @State private var rows = SCCAccount.Provider.allCases.map { Row(id: $0) }
    @State private var running = false
    @State private var started = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(mediaID == nil
                     ? "Projde všechny streamy v databázi. Soubory, které už u služby nejsou, se označí jako nefunkční (nemažou se). U velké databáze to trvá dlouho a server úlohu dokončí, i když okno zavřeš."
                     : "Projde streamy tohoto titulu. Soubory, které už u služby nejsou, se označí jako nefunkční.")
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.vertical, 6)
                ForEach(rows) { row in
                    HStack(alignment: .top, spacing: 12) {
                        Group {
                            if row.done { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                            else if row.failed { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                            else if running && row.progress != nil { ProgressView() }
                            else { Image(systemName: "circle.dashed").foregroundStyle(.secondary) }
                        }
                        .font(.title3)
                        .frame(width: 28)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row.id.title).font(.fuzeRowTitle)
                            Text(row.status).font(.footnote).foregroundStyle(.secondary)
                            if let progress = row.progress, !row.done, !row.failed {
                                ProgressView(value: progress).tint(.white)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(14)
                    .background(.white.opacity(0.06), in: .rect(cornerRadius: 20))
                    .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(0.22)))
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 90)
        }
        .containerBackground(.clear, for: .navigation)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            if !running {
                Button {
                    Task { await run() }
                } label: {
                    Text(started ? "Zkontrolovat znovu" : "Spustit kontrolu")
                        .font(.fuzeCardTitle)
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(.white, in: .rect(cornerRadius: 13))
                }
                .buttonStyle(.plain)
                .padding()
            }
        }
        .task { if mediaID != nil && !started { await run() } }
    }

    private func run() async {
        running = true
        started = true
        rows = SCCAccount.Provider.allCases.map { Row(id: $0) }
        defer { running = false }
        var changed = false
        for index in rows.indices {
            let provider = rows[index].id
            rows[index].status = "Kontroluji…"
            rows[index].progress = 0
            do {
                try await SCCAccount.shared.prepare(provider)
                for try await event in SCCAccount.shared.checkStreams(provider, mediaID: mediaID) {
                    let raw = event.raw
                    switch event.step {
                    case "loaded":
                        rows[index].status = "Streamů: \(raw["total"] as? Int ?? 0)"
                    case "progress":
                        let checked = raw["checked"] as? Int ?? 0, total = max(1, raw["total"] as? Int ?? 1)
                        rows[index].progress = Double(checked) / Double(total)
                        rows[index].status = "Zkontrolováno \(checked) z \(total)"
                    case "invalidated", "deleted":
                        changed = true
                    case "done":
                        let checked = raw["checked"] as? Int ?? 0
                        let missing = (raw["missing"] as? [Any])?.count ?? raw["invalidated"] as? Int ?? 0
                        let restored = raw["restored"] as? Int ?? 0
                        let unknown = raw["unknown"] as? Int ?? 0
                        var parts = ["zkontrolováno \(checked)"]
                        parts.append(missing == 0 ? "vše v pořádku" : "nefunkčních \(missing)")
                        if restored > 0 { parts.append("obnoveno \(restored)"); changed = true }
                        if unknown > 0 { parts.append("nejisté \(unknown)") }
                        rows[index].status = parts.joined(separator: " · ")
                        rows[index].done = true
                    case "error":
                        rows[index].status = event.message ?? "Chyba"
                        rows[index].failed = true
                    case "warning":
                        if let message = event.message { rows[index].status = message }
                    default:
                        break
                    }
                }
                if !rows[index].done && !rows[index].failed {
                    rows[index].status = "Spojení skončilo dřív – server kontrolu dokončí sám."
                    rows[index].failed = true
                }
            } catch {
                rows[index].status = error.localizedDescription
                rows[index].failed = true
            }
        }
        if changed {
            CatalogCache.clear()
            Task { await store.reload() }
        }
    }
}

/// Úprava údajů záznamu (film, seriál, řada i díl) – stejný editor jako v iOS-SCC
/// (`MediaEditView`, sekce podle typu, překlady, herci, hodnocení, tematické seznamy).
struct SCCMediaEditView: View {
    let mediaID: String
    /// Otevřeno přes NavigationLink: zpět místo Zavřít.
    var embedded = false
    var onSaved: () -> Void = {}

    var body: some View {
        MediaEditView(mediaId: mediaID, onSaved: onSaved, showsClose: !embedded)
    }
}
