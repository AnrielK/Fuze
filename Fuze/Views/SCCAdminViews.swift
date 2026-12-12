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

    var body: some View {
        NavigationStack {
            Group {
                if series {
                    SCCChildrenList(parentID: mediaID, title: title, level: .seasons)
                } else {
                    SCCStreamSearchView(mediaID: mediaID, title: title)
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
                            SCCChildrenList(parentID: child.id, title: seasonName(child), level: .episodes)
                        } else {
                            SCCStreamSearchView(mediaID: child.id, title: "\(title) · \(episodeName(child))")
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
/// analýza na serveru a uložení vybraných. Nic se neukládá bez potvrzení.
struct SCCStreamSearchView: View {
    let mediaID: String
    let title: String

    @AppStorage("sccStreamProvider") private var providerRaw = SCCAccount.Provider.webshare.rawValue
    @State private var query = ""
    @State private var results: [SCCAccount.FileResult] = []
    @State private var queries: [String] = []
    @State private var saved = Set<String>()
    @State private var selected = Set<String>()
    @State private var loading = false
    @State private var error: String?
    @State private var manual = false
    @State private var reviewing = false

    private var provider: SCCAccount.Provider { SCCAccount.Provider(rawValue: providerRaw) ?? .webshare }

    var body: some View {
        List {
            Section {
                Picker("Zdroj", selection: $providerRaw) {
                    ForEach(SCCAccount.Provider.allCases) { Text($0.title).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            } footer: {
                if let error {
                    Text(error).foregroundStyle(.red)
                } else if manual {
                    Text("Vlastní dotaz · \(results.count) souborů")
                } else if !queries.isEmpty {
                    Text("Hledáno: \(queries.joined(separator: " · ")) · \(results.count) souborů")
                }
            }

            if loading {
                HStack { Spacer(); ProgressView(); Spacer() }.listRowBackground(Color.clear)
            } else if results.isEmpty && error == nil {
                Text("Nic nenalezeno. Zkus vlastní dotaz nahoře.").foregroundStyle(.secondary)
            } else {
                Section {
                    ForEach(results) { result in
                        SCCFileRow(result: result, saved: saved.contains(result.id),
                                   selected: selected.contains(result.id)) {
                            guard !saved.contains(result.id) else { return }
                            if selected.contains(result.id) { selected.remove(result.id) } else { selected.insert(result.id) }
                        }
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Vlastní dotaz")
        .onSubmit(of: .search) { Task { await load() } }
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
            try await SCCAccount.shared.prepare(provider)
            async let savedIdents = SCCAccount.shared.savedIdents(provider, mediaID: mediaID)
            let trimmed = query.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                let found = try await SCCAccount.shared.smartSearch(provider, mediaID: mediaID)
                results = found.results
                queries = found.queries
                manual = false
            } else {
                results = try await SCCAccount.shared.search(provider, query: trimmed)
                queries = []
                manual = true
            }
            saved = await savedIdents
        } catch {
            guard !Task.isCancelled else { return }
            results = []
            self.error = error.localizedDescription
        }
    }
}

/// Řádek souboru: název, velikost, rozlišení, jazyk, shoda.
private struct SCCFileRow: View {
    let result: SCCAccount.FileResult
    let saved: Bool
    let selected: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: saved ? "checkmark.seal.fill" : selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(saved ? .green : selected ? Color.accentColor : .secondary)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 4) {
                    Text(result.name).font(.subheadline).lineLimit(3)
                        .foregroundStyle(saved ? .secondary : .primary)
                    HStack(spacing: 6) {
                        ForEach(badges, id: \.self) { badge in
                            Text(badge)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(.white.opacity(0.14), in: .rect(cornerRadius: 4))
                        }
                        if let size = result.size, size > 0 {
                            Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                        }
                        if let match = result.match {
                            Text("shoda \(Int((match * 100).rounded())) %")
                                .foregroundStyle(result.strong ? .green : .secondary)
                        }
                        if result.votes.up + result.votes.down > 0 {
                            Text("👍 \(result.votes.up) 👎 \(result.votes.down)")
                        }
                        if saved { Text("uloženo").foregroundStyle(.green) }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var badges: [String] {
        let name = result.name.lowercased()
        func has(_ pattern: String) -> Bool { name.range(of: pattern, options: .regularExpression) != nil }
        var out: [String] = []
        if has("2160p|\\b4k\\b|uhd") { out.append("4K") }
        else if has("1080p") { out.append("1080p") }
        else if has("720p") { out.append("720p") }
        if has("\\bdv\\b|dovi|dolby.?vision") { out.append("DV") }
        else if has("hdr") { out.append("HDR") }
        if has("cz.?dab|czdab|dabing|\\bcz\\b") { out.append("CZ") }
        else if let language = result.language { out.append(language.uppercased()) }
        if has("titulky|\\bcz.?tit|\\bsub") { out.append("tit.") }
        return out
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
        List {
            Section {
                HStack(spacing: 10) {
                    if running { ProgressView() }
                    else if saved != nil { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                    else if error != nil { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    Text(error ?? phase).font(.subheadline)
                }
            }
            if !candidates.isEmpty {
                Section("\(provider.title) · výsledek analýzy") {
                    ForEach(candidates) { row($0) }
                }
            }
        }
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
                    Text(candidate.name).font(.subheadline).lineLimit(2)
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
            }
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
