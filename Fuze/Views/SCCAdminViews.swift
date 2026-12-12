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
                    Label("Nejdřív nainstaluj doplněk Stream Cinema v Nastavení → Doplňky. Přihlášení jde na jeho server.",
                          systemImage: "puzzlepiece.extension")
                        .foregroundStyle(.secondary)
                }
            } else if let user = account.user {
                Section {
                    LabeledContent("Uživatel", value: user.username)
                    LabeledContent("Role", value: user.role.title)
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
                        .font(.headline)
                    Text(title).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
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
                    .font(.subheadline.weight(.semibold))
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
    enum Mode { case saved, add, edit }
    let mediaID: String
    let title: String
    let series: Bool
    var year: String? = nil
    var mode: Mode = .add

    var body: some View {
        NavigationStack {
            Group {
                if series {
                    SCCChildrenList(parentID: mediaID, title: title, showTitle: title, level: .seasons, mode: mode)
                } else if mode == .edit {
                    SCCMediaEditView(mediaID: mediaID)
                } else if mode == .saved {
                    SCCSavedStreamsView(mediaID: mediaID, title: title,
                                        terms: [title] + (year.map { ["\(title) \($0)"] } ?? []))
                } else {
                    SCCStreamSearchView(mediaID: mediaID, title: title,
                                        terms: [title] + (year.map { ["\(title) \($0)"] } ?? []))
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { SCCCloseButton() }
            }
        }
    }
}

private struct SCCCloseButton: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Button { dismiss() } label: { Image(systemName: "xmark") }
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

    @State private var children: [SCCAccount.Child]?
    @State private var error: String?
    @State private var editing: EditTarget?

    struct EditTarget: Identifiable { let id: String }

    var body: some View {
        List {
            if let error {
                Text(error).foregroundStyle(.secondary)
            } else if let children {
                if children.isEmpty {
                    Text(level == .seasons ? "Seriál zatím nemá v databázi žádné řady." : "Řada nemá žádné díly.")
                        .foregroundStyle(.secondary)
                }
                ForEach(children) { child in
                    NavigationLink {
                        if level == .episodes && mode == .edit {
                            SCCMediaEditView(mediaID: child.id, embedded: true)
                        } else if level == .seasons {
                            SCCChildrenList(parentID: child.id, title: seasonName(child), showTitle: showTitle,
                                            level: .episodes, mode: mode)
                        } else {
                            let terms = [showTitle + String(format: " S%02dE%02d", child.season ?? 0, child.episode ?? 0)]
                            if mode == .saved {
                                SCCSavedStreamsView(mediaID: child.id, title: "\(title) · \(episodeName(child))", terms: terms)
                            } else {
                                SCCStreamSearchView(mediaID: child.id, title: "\(title) · \(episodeName(child))", terms: terms)
                            }
                        }
                    } label: {
                        HStack {
                            Text(level == .seasons ? seasonName(child) : episodeName(child)).lineLimit(1)
                            Spacer()
                            if level == .episodes {
                                Text(child.streams == 0 ? "bez streamů" : "\(child.streams)")
                                    .foregroundStyle(child.streams == 0 ? .orange : .secondary)
                                    .font(.subheadline)
                            }
                        }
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
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // Na seznamu dílů jde upravit i samotná řada.
            if level == .episodes {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Upravit řadu", systemImage: "pencil") { editing = EditTarget(id: parentID) }
                }
            }
        }
        .sheet(item: $editing) { target in
            NavigationStack { SCCMediaEditView(mediaID: target.id) }
                .presentationBackground(.ultraThinMaterial)
        }
        .task {
            do { children = try await SCCAccount.shared.children(of: parentID) }
            catch { self.error = error.localizedDescription }
        }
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
            LazyVStack(alignment: .leading, spacing: 10) {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 6)
                }
                if needsLogin, !loading {
                    Button {
                        loginShown = true
                    } label: {
                        Text("Přihlásit k \(provider.title)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(.white, in: .rect(cornerRadius: 13))
                    }
                    .buttonStyle(.plain)
                    Text("Přihlášení z doplňku propadlo. Server se přihlásí tvým jménem a heslem, heslo neukládá. Natrvalo to spraví nové nastavení doplňku Stream Cinema.")
                        .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 6)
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
                        .font(.subheadline.weight(.semibold))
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
                    ? try await SCCAccount.shared.search(provider, query: trimmed)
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

    private var lower: String { result.name.lowercased() }
    private func has(_ pattern: String) -> Bool { lower.range(of: pattern, options: .regularExpression) != nil }

    private var quality: String? {
        if has(#"2160p|\b4k\b|uhd"#) { return "4K" }
        for value in ["1440p", "1080p", "720p", "576p", "480p"] where lower.contains(value) { return value }
        return nil
    }

    private var badges: [String] {
        var list: [String] = []
        if has(#"\bdv\b|dovi|dolby.?vision"#) { list.append("DV") }
        if lower.contains("hdr10+") { list.append("HDR10+") } else if lower.contains("hdr") { list.append("HDR") }
        if lower.contains("atmos") { list.append("Atmos") }
        if has(#"hevc|x265|h\.?265"#) { list.append("HEVC") }
        if has(#"cz.?tit|titulky"#) { list.append("CZ titulky") }
        else if has(#"cz.?dab|dabing|\bcz\b|\bcze\b"#) { list.append("CZ") }
        else if let language = result.language { list.append(language.uppercased()) }
        return list
    }

    private var details: String {
        var parts: [String] = []
        if let size = result.size, size > 0 { parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
        if let match = result.match { parts.append("shoda \(Int((match * 100).rounded())) %") }
        if result.votes.up + result.votes.down > 0 { parts.append("👍 \(result.votes.up)  👎 \(result.votes.down)") }
        if saved { parts.append("uloženo") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(quality ?? "SD")
                .font(.system(size: 12, weight: .heavy, design: .rounded))
                .frame(width: 52, height: 34)
                .background(.white.opacity(quality == "4K" ? 0.22 : 0.12), in: .rect(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(.white.opacity(0.15)))
            VStack(alignment: .leading, spacing: 4) {
                Text(result.name).font(.subheadline.weight(.semibold)).lineLimit(3)
                    .foregroundStyle(saved ? .secondary : .primary)
                if !details.isEmpty {
                    Text(details).font(.caption).foregroundStyle(.secondary)
                }
                if !badges.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(badges, id: \.self) { badge in
                            Text(badge)
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(.white.opacity(0.1), in: .capsule)
                                .overlay(Capsule().stroke(.white.opacity(0.15)))
                        }
                    }
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 4)
            Group {
                if saved {
                    // Jako zhlédnutá epizoda: zelená fajfka v tmavém kolečku.
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.green)
                        .padding(6)
                        .background(.black.opacity(0.35), in: .circle)
                        .frame(width: 40, height: 40)
                        .accessibilityLabel("Už v databázi")
                } else {
                    SCCCircleIcon(symbol: selected ? "checkmark" : "plus", selected: selected)
                }
            }
            .padding(.top, 2)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(selected ? 0.16 : 0.06), in: .rect(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(selected ? 0.7 : 0.22), lineWidth: selected ? 1.5 : 1))
        .contentShape(.rect(cornerRadius: 20))
    }

    static var placeholder: some View {
        HStack(alignment: .top, spacing: 12) {
            RoundedRectangle(cornerRadius: 9).fill(.white.opacity(0.1)).frame(width: 52, height: 34)
            VStack(alignment: .leading, spacing: 8) {
                SkeletonLine(width: 200, height: 14)
                SkeletonLine(width: 140, height: 10)
                SkeletonLine(width: 90, height: 10)
            }
            Spacer()
        }
        .padding(14)
        .background(.white.opacity(0.06), in: .rect(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(0.08)))
    }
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

    private var local: Bool { provider == .hellspy }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    if running { ProgressView() }
                    else if saved != nil { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                    else if error != nil { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    Text(error ?? phase).font(.subheadline)
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 4)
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
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(.white, in: .rect(cornerRadius: 13))
                }
                .buttonStyle(.plain)
                .disabled(selected.isEmpty || saving)
                .padding()
            }
        }
        .task { if candidates.isEmpty && !running { await run() } }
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
    private static func reason(_ raw: String?) -> String? {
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
            phase = count == 1 ? "Uložen 1 stream." : "Uloženo \(count) streamů."
            onSaved()
            CatalogCache.clear()
            Task { await store.reload() }
        } catch {
            self.error = error.localizedDescription
        }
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
            LazyVStack(alignment: .leading, spacing: 10) {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 6)
                }
                if let streams {
                    ForEach(shownProviders, id: \.self) { provider in
                        if filter == nil, providers.count > 1, let provider {
                            Text(Self.providerName(provider))
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.top, 10)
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
    var notes: [(text: String, color: Color)] = []
    @ViewBuilder var trailing: () -> Trailing

    private var quality: String {
        let height = max(info.height ?? 0, (info.width ?? 0) * 9 / 16)
        switch height {
        case 1600...: return "4K"
        case 1300...: return "1440p"
        case 1000...: return "1080p"
        case 700...: return "720p"
        case 1...: return "SD"
        default: return "–"
        }
    }

    private static func short(_ language: String?) -> String? {
        guard let code = language?.lowercased().prefix(2) else { return nil }
        switch code {
        case "cs", "cz": return "CZ"
        case "en": return "EN"
        case "sk": return "SK"
        default: return nil
        }
    }

    private var hdrLabel: String {
        let hdr = (info.hdr ?? "").lowercased()
        if hdr.contains("dolby") || hdr.contains("dv") || hdr.contains("dovi") { return "DV" }
        if hdr.contains("hdr10+") { return "HDR10+" }
        if hdr.contains("hdr10") { return "HDR10" }
        if hdr.contains("hlg") { return "HLG" }
        if hdr.contains("hdr") || hdr.contains("pq") || hdr == "1" || hdr == "true" { return "HDR" }
        return "SDR"
    }

    private static func audioName(_ codec: String?) -> String? {
        guard let codec = codec?.uppercased(), !codec.isEmpty else { return nil }
        if codec.contains("TRUEHD") || codec.contains("MLP") { return "TrueHD" }
        if codec.contains("EAC3") || codec.contains("E-AC-3") { return "DDP" }
        if codec.contains("AC3") || codec.contains("AC-3") { return "DD" }
        if codec.contains("DTS") { return "DTS" }
        if codec.contains("AAC") { return "AAC" }
        if codec.contains("FLAC") { return "FLAC" }
        if codec.contains("OPUS") { return "Opus" }
        return codec
    }

    private var durationText: String? {
        guard let seconds = info.duration, seconds > 60 else { return nil }
        let minutes = Int((seconds / 60).rounded())
        return minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) min" : "\(minutes) min"
    }

    private var lines: [String] {
        var out: [String] = []
        if info.codec != nil || info.height != nil {
            out.append([info.codec.map { "▣ \($0.uppercased())" }, "◆ \(hdrLabel)"].compactMap { $0 }.joined(separator: " "))
        }

        // Zvuk jako v doplňku: kodeky české stopy (jinak anglické, jinak všech) a nejvíc kanálů.
        let czech = info.audio.filter { Self.short($0.language) == "CZ" }
        let english = info.audio.filter { Self.short($0.language) == "EN" }
        let picked = !czech.isEmpty ? czech : !english.isEmpty ? english : info.audio
        var names: [String] = []
        for track in picked { if let name = Self.audioName(track.codec), !names.contains(name) { names.append(name) } }
        let channels = picked.compactMap { Int(($0.channels ?? "").prefix { $0.isNumber }) }.max() ?? 0
        if !names.isEmpty {
            let layout = channels >= 8 ? "7.1" : channels == 7 ? "6.1" : channels == 6 ? "5.1" : channels == 2 ? "2.0" : channels == 1 ? "1.0" : nil
            out.append("♫ " + names.joined(separator: " · ") + (layout.map { " ♯ \($0)" } ?? ""))
        }

        let provider = info.provider.map { ["webshare": "Webshare", "fastshare": "Fastshare", "hellspy": "Hellspy"][$0] ?? $0 }
        let size = info.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let sizeLine = [size, durationText, provider, info.score.map { "skóre \($0)" }].compactMap { $0 }
        if !sizeLine.isEmpty { out.append("◈ " + sizeLine.joined(separator: " · ")) }

        var languages: [String] = []
        for track in info.audio { if let code = Self.short(track.language), !languages.contains(code) { languages.append(code) } }
        var subtitles: [String] = []
        for code in info.subtitles.compactMap({ Self.short($0) }) where !subtitles.contains(code) { subtitles.append(code) }
        let order = ["CZ", "EN", "SK"]
        languages.sort { order.firstIndex(of: $0)! < order.firstIndex(of: $1)! }
        subtitles.sort { order.firstIndex(of: $0)! < order.firstIndex(of: $1)! }
        var flag = languages.joined(separator: " • ")
        if !subtitles.isEmpty {
            let sub = "SUB(" + subtitles.joined(separator: " • ") + ")"
            flag = flag.isEmpty ? sub : flag + " · " + sub
        }
        if !flag.isEmpty { out.append("⚑ " + flag) }
        return out
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(quality)
                .font(.system(size: 12, weight: .heavy, design: .rounded))
                .frame(width: 52, height: 34)
                .background(.white.opacity(quality == "4K" ? 0.22 : 0.12), in: .rect(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(.white.opacity(0.15)))
            VStack(alignment: .leading, spacing: 4) {
                Text(info.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                    Text(note.text).font(.caption).foregroundStyle(note.color).lineLimit(3)
                }
            }
            Spacer(minLength: 4)
            trailing()
                .padding(.top, 2)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(selected ? 0.16 : 0.06), in: .rect(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(selected ? 0.7 : 0.22), lineWidth: selected ? 1.5 : 1))
        .opacity(dimmed ? 0.6 : 1)
        .contentShape(.rect(cornerRadius: 20))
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
        SCCStreamCard(info: SCCStreamInfo(stream), selected: selected, dimmed: !stream.validated,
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
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 6)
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
                            Text(row.id.title).font(.headline)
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
                        .font(.subheadline.weight(.semibold))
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

/// Úprava všech údajů záznamu v databázi (film, seriál, řada i díl). Každé pole dokumentu
/// má vlastní řádek; chráněná pole (ID, vazby, agregáty streamů, data přidání) jsou jen ke čtení.
/// Ukládá se jen to, co se změnilo (`PATCH /admin/api/media/{id}/full`).
struct SCCMediaEditView: View {
    @Environment(\.dismiss) private var dismiss
    let mediaID: String
    /// Otevřeno přes NavigationLink: zpět místo Zrušit.
    var embedded = false
    var onSaved: () -> Void = {}

    enum Kind { case text, number, bool, list, json, readOnly }

    struct Field: Identifiable {
        let id: String            // cesta, např. info_labels.year
        let kind: Kind
        let original: Any?
        var text: String
        var flag: Bool
        let isInteger: Bool
    }

    struct FieldGroup: Identifiable {
        let id: String
        let title: String
        var fields: [Field]
    }

    @State private var groups: [FieldGroup] = []
    @State private var loaded = false
    @State private var error: String?
    @State private var saving = false
    @State private var mediatype = ""

    /// Stejný seznam jako `_FULL_PROTECTED` na serveru.
    private static let protected = ["_id", "available_streams", "stream_info", "streams_format_info", "play_count",
                                    "info_labels.mediatype", "info_labels.dateadded",
                                    "info_labels.last_stream_dateadded", "root_parent", "parent_id"]

    private static let names: [String: String] = [
        "title": "Název", "plot": "Popis", "originaltitle": "Originální název", "year": "Rok",
        "mpaa": "Přístupnost", "genre": "Žánry", "director": "Režie", "writer": "Scénář", "studio": "Studio",
        "country": "Země", "premiered": "Premiéra", "duration": "Délka (s)", "rating": "Hodnocení",
        "votes": "Hlasy", "tagline": "Slogan", "season": "Řada", "episode": "Díl", "status": "Stav",
        "tvshowtitle": "Název seriálu", "sorttitle": "Řadicí název", "trailer": "Trailer",
        "tmdb": "TMDB", "imdb": "IMDb", "csfd": "ČSFD", "trakt": "Trakt", "tvdb": "TVDB",
        "tags": "Štítky", "popularity": "Popularita", "is_concert": "Koncert",
        "original_language": "Původní jazyk", "poster": "Plakát", "fanart": "Pozadí", "thumb": "Náhled",
        "clearlogo": "Logo", "banner": "Banner", "cast": "Herci", "aired": "Vysíláno",
    ]

    private static let groupNames: [String: String] = [
        "info_labels": "Údaje", "services": "Odkazy", "art": "Obrázky", "ratings": "Hodnocení",
        "cast": "Herci",
    ]

    var body: some View {
        Form {
            if let error {
                Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            }
            if loaded {
                ForEach($groups) { $group in
                    Section(group.title) {
                        ForEach($group.fields) { $field in row($field) }
                    }
                }
            } else if error == nil {
                HStack { Spacer(); ProgressView(); Spacer() }.listRowBackground(Color.clear)
            }
        }
        .scrollContentBackground(.hidden)
        .containerBackground(.clear, for: .navigation)
        .navigationTitle(mediatype.isEmpty ? "Upravit údaje" : "Upravit · \(mediatype)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embedded {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Zrušit", systemImage: "xmark") { dismiss() }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                if saving { ProgressView() } else {
                    Button("Uložit", systemImage: "checkmark") { Task { await save() } }
                        .disabled(!loaded)
                }
            }
        }
        .task { if !loaded { await load() } }
    }

    private func label(_ path: String) -> String {
        let key = String(path.split(separator: ".").last ?? Substring(path))
        if let index = Int(key) { return "#\(index + 1)" }
        return Self.names[key] ?? key
    }

    @ViewBuilder
    private func row(_ field: Binding<Field>) -> some View {
        let name = label(field.wrappedValue.id)
        switch field.wrappedValue.kind {
        case .bool:
            Toggle(name, isOn: field.flag)
        case .number:
            LabeledContent(name) {
                TextField(name, text: field.text).keyboardType(.decimalPad).multilineTextAlignment(.trailing)
            }
        case .readOnly:
            LabeledContent(name) {
                Text(field.wrappedValue.text).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
            }
        case .json:
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.caption).foregroundStyle(.secondary)
                TextField(name, text: field.text, axis: .vertical)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(3...14)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
        case .list:
            VStack(alignment: .leading, spacing: 4) {
                Text(name + " (oddělené čárkou)").font(.caption).foregroundStyle(.secondary)
                TextField(name, text: field.text, axis: .vertical).lineLimit(1...6)
            }
        case .text:
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.caption).foregroundStyle(.secondary)
                TextField(name, text: field.text, axis: .vertical)
                    .lineLimit(field.wrappedValue.text.count > 60 ? 3...12 : 1...4)
            }
        }
    }

    // MARK: Načtení a rozložení dokumentu na pole

    private static func isProtected(_ path: String) -> Bool {
        protected.contains { path == $0 || path.hasPrefix($0 + ".") }
    }

    private static func display(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "" }
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]),
           let text = String(data: data, encoding: .utf8) { return text }
        return "\(value)"
    }

    /// Hodnoty, které JSON ztrácí (ObjectId, datum z BSON) – úprava by změnila typ v databázi.
    private static func isOpaque(_ value: Any?) -> Bool {
        if let dict = value as? [String: Any], dict.keys.contains(where: { $0.hasPrefix("$") }) { return true }
        if let string = value as? String,
           string.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}"#, options: .regularExpression) != nil { return true }
        return false
    }

    private static func field(_ path: String, _ value: Any?) -> Field {
        let text = display(value)
        if isProtected(path) || isOpaque(value) {
            return Field(id: path, kind: .readOnly, original: value, text: text, flag: false, isInteger: false)
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return Field(id: path, kind: .bool, original: value, text: text, flag: number.boolValue, isInteger: false)
            }
            let integer = number.doubleValue == number.doubleValue.rounded() && !text.contains(".")
            return Field(id: path, kind: .number, original: value, text: text, flag: false, isInteger: integer)
        }
        if let array = value as? [Any], array.allSatisfy({ $0 is String }) {
            return Field(id: path, kind: .list, original: value,
                         text: (array as? [String] ?? []).joined(separator: ", "), flag: false, isInteger: false)
        }
        if value is [Any] || value is [String: Any] {
            return Field(id: path, kind: .json, original: value, text: text, flag: false, isInteger: false)
        }
        return Field(id: path, kind: .text, original: value, text: text, flag: false, isInteger: false)
    }

    private func load() async {
        do {
            let doc = try await SCCAccount.shared.media(mediaID)
            let type = (doc["info_labels"] as? [String: Any])?["mediatype"] as? String ?? ""
            mediatype = ["movie": "film", "tvshow": "seriál", "season": "řada", "episode": "díl"][type] ?? type
            var built: [FieldGroup] = []
            var general: [Field] = []

            // Překlady: každý jazyk vlastní sekce (title, plot…), cesta i18n_info_labels.<index>.<klíč>.
            for (index, entry) in (doc["i18n_info_labels"] as? [[String: Any]] ?? []).enumerated() {
                let lang = entry["lang"] as? String ?? "?"
                let fields = entry.keys.sorted { ($0 == "title" ? 0 : $0 == "plot" ? 1 : 2, $0) < ($1 == "title" ? 0 : $1 == "plot" ? 1 : 2, $1) }
                    .filter { $0 != "lang" }
                    .map { Self.field("i18n_info_labels.\(index).\($0)", entry[$0]) }
                built.append(FieldGroup(id: "i18n.\(index)", title: "Jazyk \(lang)", fields: fields))
            }
            built.sort { a, b in a.title == "Jazyk cs" || (b.title != "Jazyk cs" && a.title < b.title) }

            let order = ["info_labels", "services", "art"]
            let keys = doc.keys.filter { $0 != "i18n_info_labels" }.sorted { a, b in
                (order.firstIndex(of: a) ?? 99, a) < (order.firstIndex(of: b) ?? 99, b)
            }
            for key in keys {
                let value = doc[key]
                if let dict = value as? [String: Any], !Self.isOpaque(dict), !Self.isProtected(key) {
                    let preferred = ["title", "originaltitle", "year", "plot", "season", "episode"]
                    let fields = dict.keys.sorted { a, b in
                        (preferred.firstIndex(of: a) ?? 99, a) < (preferred.firstIndex(of: b) ?? 99, b)
                    }.map { Self.field("\(key).\($0)", dict[$0]) }
                    built.append(FieldGroup(id: key, title: Self.groupNames[key] ?? key, fields: fields))
                } else {
                    general.append(Self.field(key, value))
                }
            }
            // Jen ke čtení až na konec, ať nepřekáží.
            general.sort { ($0.kind == .readOnly ? 1 : 0, $0.id) < ($1.kind == .readOnly ? 1 : 0, $1.id) }
            if !general.isEmpty { built.append(FieldGroup(id: "_general", title: "Ostatní", fields: general)) }
            groups = built
            loaded = true
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: Uložení

    private func save() async {
        var set: [String: Any] = [:]
        for group in groups {
            for field in group.fields where field.kind != .readOnly {
                guard let value = parsed(field) else {
                    error = "„\(label(field.id))“: neplatný JSON."
                    return
                }
                if !Self.same(value, field.original) { set[field.id] = value }
            }
        }
        guard !set.isEmpty else { return dismiss() }
        saving = true
        defer { saving = false }
        do {
            try await SCCAccount.shared.updateMedia(mediaID, set: set)
            onSaved()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func parsed(_ field: Field) -> Any? {
        let trimmed = field.text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch field.kind {
        case .bool: return field.flag
        case .number:
            if trimmed.isEmpty { return NSNull() }
            let normalized = trimmed.replacingOccurrences(of: ",", with: ".")
            if field.isInteger, let value = Int(normalized) { return value }
            return Double(normalized) ?? trimmed
        case .list:
            return trimmed.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        case .json:
            guard let data = trimmed.data(using: .utf8),
                  let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
            return value
        case .text: return field.text
        case .readOnly: return field.original
        }
    }

    private static func same(_ a: Any?, _ b: Any?) -> Bool {
        display(a) == display(b) && ((a == nil || a is NSNull) == (b == nil || b is NSNull) || display(a).isEmpty)
    }
}
