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
                    Text(finished != nil ? "Přidáno do databáze" : error != nil ? "Import se nezdařil" : "Přidávám do databáze")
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
struct SCCAddStreamsSheet: View {
    let mediaID: String
    let title: String
    let series: Bool
    var year: String? = nil

    var body: some View {
        NavigationStack {
            Group {
                if series {
                    SCCChildrenList(parentID: mediaID, title: title, showTitle: title, level: .seasons)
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

    @State private var children: [SCCAccount.Child]?
    @State private var error: String?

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
                        if level == .seasons {
                            SCCChildrenList(parentID: child.id, title: seasonName(child), showTitle: showTitle, level: .episodes)
                        } else {
                            SCCStreamSearchView(mediaID: child.id, title: "\(title) · \(episodeName(child))",
                                                terms: [showTitle + String(format: " S%02dE%02d", child.season ?? 0, child.episode ?? 0)])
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
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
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

    private var provider: SCCAccount.Provider { SCCAccount.Provider(rawValue: providerRaw) ?? .webshare }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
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
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Vlastní dotaz", text: $query)
                        .focused($searchFocused)
                        .submitLabel(.search)
                        .autocorrectionDisabled()
                        .onSubmit { Task { await load() } }
                    if !query.isEmpty {
                        Button { query = ""; searchFocused = false } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 42)
                .glassEffect(.regular, in: .capsule)
                .overlay(Capsule().stroke(.white.opacity(0.18)))
            }
            .padding(.horizontal)
            .padding(.bottom, 10)
        }
        .overlay {
            if !loading && results.isEmpty && error == nil {
                ContentUnavailableView(manual ? "Nic nenalezeno" : "Žádné soubory", systemImage: "magnifyingglass",
                                       description: Text("Zkus vlastní dotaz nebo jiný zdroj."))
            }
        }
        .containerBackground(.clear, for: .navigation)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: query) { _, new in
            if new.isEmpty && manual { Task { await load() } }
        }
        .onChange(of: providerRaw) { Task { await load() } }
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

    private func load() async {
        let provider = provider
        loading = true
        error = nil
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
                .font(.system(size: 13, weight: .heavy, design: .rounded))
                .frame(width: 52, height: 34)
                .background(.white.opacity(quality == "4K" ? 0.22 : 0.12), in: .rect(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(.white.opacity(0.15)))
            VStack(alignment: .leading, spacing: 4) {
                Text(result.name).font(.headline).lineLimit(3)
                    .foregroundStyle(saved ? .secondary : .primary)
                if !details.isEmpty {
                    Text(details).font(.footnote).foregroundStyle(.secondary)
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
            Image(systemName: saved ? "checkmark.seal.fill" : selected ? "checkmark" : "plus")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(saved ? .green : selected ? .black : .white)
                .frame(width: 36, height: 36)
                .background(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.white.opacity(0.12)), in: .circle)
                .padding(.top, 2)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(selected ? 0.12 : 0.06), in: .rect(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(selected ? 0.3 : 0.08)))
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

/// Analýza vybraných souborů na serveru (MediaInfo) a uložení zvolených streamů.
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
        var status: String      // analyzing / would_add / skipped / failed
        var detail: String?
        var score: Int?
    }

    @State private var phase = "Analyzuji…"
    @State private var candidates: [Candidate] = []
    @State private var selected = Set<String>()
    @State private var runID: String?
    @State private var running = false
    @State private var saving = false
    @State private var saved: Int?
    @State private var error: String?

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
                ForEach(candidates) { row($0) }
            }
            .padding(.horizontal)
            .padding(.bottom, 90)
        }
        .containerBackground(.clear, for: .navigation)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            if runID != nil, saved == nil, !running {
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

    @ViewBuilder
    private func row(_ candidate: Candidate) -> some View {
        let selectable = candidate.status == "would_add" && runID != nil && saved == nil
        Button {
            guard selectable else { return }
            if selected.contains(candidate.id) { selected.remove(candidate.id) } else { selected.insert(candidate.id) }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Group {
                    switch candidate.status {
                    case "analyzing": ProgressView()
                    case "would_add":
                        Image(systemName: selected.contains(candidate.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected.contains(candidate.id) ? Color.accentColor : .secondary)
                    case "skipped": Image(systemName: "minus.circle").foregroundStyle(.secondary)
                    default: Image(systemName: "xmark.circle").foregroundStyle(.red)
                    }
                }
                .frame(width: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text(candidate.name).font(.headline).lineLimit(3)
                        .foregroundStyle(candidate.status == "would_add" || candidate.status == "analyzing" ? .primary : .secondary)
                    HStack(spacing: 6) {
                        if let size = candidate.size {
                            Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                        }
                        if let score = candidate.score { Text("skóre \(score)") }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    if let detail = candidate.detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(selected.contains(candidate.id) ? 0.12 : 0.06), in: .rect(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(selected.contains(candidate.id) ? 0.3 : 0.08)))
            .contentShape(.rect(cornerRadius: 20))
        }
        .buttonStyle(.plain)
    }

    private func run() async {
        running = true
        error = nil
        defer { running = false }
        do {
            try await SCCAccount.shared.prepare(provider)
            for try await event in SCCAccount.shared.analyze(provider, mediaID: mediaID, files: files) {
                let raw = event.raw
                switch event.step {
                case "analyzing":
                    guard let ident = raw["ident"] as? String else { break }
                    phase = "Analyzuji \(raw["idx"] as? Int ?? 0). z \(raw["total"] as? Int ?? files.count)…"
                    if !candidates.contains(where: { $0.id == ident }) {
                        candidates.append(Candidate(id: ident, name: raw["name"] as? String ?? ident,
                                                    size: (raw["size"] as? NSNumber)?.int64Value, status: "analyzing"))
                    }
                case "result":
                    guard let ident = raw["ident"] as? String,
                          let index = candidates.firstIndex(where: { $0.id == ident }) else { break }
                    let status = raw["status"] as? String ?? "failed"
                    candidates[index].status = status
                    candidates[index].score = (raw["score"] as? NSNumber)?.intValue
                    candidates[index].detail = status == "would_add" ? Self.summary(raw) : raw["reason"] as? String
                    if status == "would_add" { selected.insert(ident) }
                case "done":
                    runID = raw["run_id"] as? String
                    let ready = candidates.filter { $0.status == "would_add" }.count
                    phase = ready == 0 ? "Žádný soubor nejde uložit." : "Hotovo – k uložení \(ready). Vyber, co uložit."
                case "error":
                    error = event.message ?? "Neznámá chyba"
                default:
                    if let message = event.message { phase = message }
                }
            }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func save() async {
        guard let runID else { return }
        saving = true
        defer { saving = false }
        do {
            let count = try await SCCAccount.shared.commit(provider, runID: runID, idents: Array(selected))
            saved = count
            phase = count == 1 ? "Uložen 1 stream." : "Uloženo \(count) streamů."
            onSaved()
            CatalogCache.clear()
            Task { await store.reload() }
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// „2160p HEVC HDR · cs, en · titulky 3".
    private static func summary(_ raw: [String: Any]) -> String {
        var parts: [String] = []
        if let video = raw["video"] as? [String: Any] {
            var line: [String] = []
            if let height = (video["height"] as? NSNumber)?.intValue { line.append("\(height)p") }
            if let codec = video["codec"] as? String { line.append(codec.uppercased()) }
            if let hdr = video["hdr"] as? String, !hdr.isEmpty { line.append(hdr) }
            if !line.isEmpty { parts.append(line.joined(separator: " ")) }
        }
        let langs = (raw["audio_langs"] as? [Any])?.compactMap { $0 as? String } ?? []
        if !langs.isEmpty { parts.append(langs.joined(separator: ", ")) }
        if let subs = raw["subtitles"] as? [Any], !subs.isEmpty { parts.append("titulky \(subs.count)") }
        if let warn = raw["warn"] as? String, !warn.isEmpty { parts.append(warn) }
        if let warnings = raw["warnings"] as? [String], !warnings.isEmpty { parts.append(warnings.joined(separator: "; ")) }
        return parts.joined(separator: " · ")
    }
}
