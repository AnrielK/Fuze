import SwiftUI

struct PosterCard: View {
    let item: MetaPreview
    /// Bez šířky se karta přizpůsobí buňce mřížky; výchozí šířka je ze stylu karty plakátu.
    var width: CGFloat? = PosterCard.styled
    var progress: Double? = nil

    /// Značka „šířka podle nastavení“ (Nastavení → Vzhled → Styl karty plakátu).
    static let styled: CGFloat = -1
    @State private var style = PosterStyle.shared

    private var image: URL? {
        let path = style.landscape ? (item.background ?? item.poster) : item.poster
        return path.flatMap(URL.init(string:))
    }

    var body: some View {
        let corner = CGFloat(style.corner)
        VStack(alignment: .leading, spacing: 4) {
            Color.clear
                .aspectRatio(style.aspect, contentMode: .fit)
                .overlay {
                    CachedImage(url: image) { $0.resizable().scaledToFill() } placeholder: {
                        Rectangle().fill(.white.opacity(0.08))
                            .overlay(Image(systemName: "film").foregroundStyle(.secondary))
                    }
                }
                .overlay { PosterDepthOverlay(corner: corner) }
                .overlay(alignment: .bottom) {
                    if let progress { ProgressView(value: progress).tint(.white).padding(8) }
                }
                .clipShape(.rect(cornerRadius: corner, style: .continuous))
            if !style.hideLabels {
                Text(item.name).font(.footnote.weight(.medium)).lineLimit(1)
                Text(item.year ?? " ").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(width: width == PosterCard.styled ? style.cardWidth : width)
    }
}

struct CatalogRow: View {
    let row: HomeRow
    var search: String? = nil

    @State private var items: [MetaPreview] = []
    @State private var error: String?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !(loaded && items.isEmpty && error == nil) {
                SectionHeader(title: row.title, subtitle: row.subtitle,
                              route: items.isEmpty ? nil : CatalogRoute(row: row, search: search))
                if let error {
                    Text(error).font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                } else if !loaded {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 250)
                } else {
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 14) {
                            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                                NavigationLink(value: item) { PosterCard(item: item) }
                                    .buttonStyle(.plain)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    .contentMargins(.horizontal, 16, for: .scrollContent)
                }
            }
        }
        .task(id: search) { await load() }
    }

    private func load() async {
        loaded = false
        error = nil
        do {
            items = try await AddonClient.catalog(base: row.addon.base, type: row.catalog.type,
                                                  id: row.catalog.id, search: search)
        } catch {
            if Task.isCancelled { return }
            self.error = error.localizedDescription
        }
        loaded = true
    }
}

/// Celý katalog v mřížce, další stránky se načítají při posunu.
/// Celý katalog v mřížce, další stránky se načítají při posunu. Filtry řadí a třídí načtené tituly.
struct CatalogGridView: View {
    let route: CatalogRoute

    init(route: CatalogRoute) {
        self.route = route
        // Uložené řazení a filtry tohoto katalogu.
        let store = UserDefaults.standard
        let prefix = "grid.\(route.storageKey)."
        _sort = State(initialValue: Sort(rawValue: store.string(forKey: prefix + "sort") ?? "") ?? .original)
        _years = State(initialValue: Years(rawValue: store.string(forKey: prefix + "years") ?? "") ?? .all)
        _letters = State(initialValue: Letters(rawValue: store.string(forKey: prefix + "letters") ?? "") ?? .all)
        _hideWithoutPoster = State(initialValue: store.bool(forKey: prefix + "noPoster"))
    }

    private func savePreferences() {
        let store = UserDefaults.standard
        let prefix = "grid.\(route.storageKey)."
        store.set(sort.rawValue, forKey: prefix + "sort")
        store.set(years.rawValue, forKey: prefix + "years")
        store.set(letters.rawValue, forKey: prefix + "letters")
        store.set(hideWithoutPoster, forKey: prefix + "noPoster")
    }

    private enum Sort: String, CaseIterable {
        case original = "Původní pořadí", random = "Náhodně", titleAZ = "Název A→Z", titleZA = "Název Z→A"
        case newest = "Nejnovější", oldest = "Nejstarší"
    }

    private enum Years: String, CaseIterable {
        case all = "Všechny roky", thisYear = "Letos", last2 = "Poslední 2 roky", last5 = "Posledních 5 let"
        case classic = "Klasika (před 2000)"

        func matches(_ year: Int?) -> Bool {
            let now = Calendar.current.component(.year, from: .now)
            switch self {
            case .all: return true
            case .thisYear: return year == now
            case .last2: return (year ?? 0) >= now - 1
            case .last5: return (year ?? 0) >= now - 4
            case .classic: return (year ?? 9999) < 2000
            }
        }
    }

    private enum Letters: String, CaseIterable {
        case all = "Všechny názvy", af = "A – F", gl = "G – L", mr = "M – R", sz = "S – Z", digits = "# (0–9)"

        func matches(_ name: String) -> Bool {
            guard self != .all else { return true }
            let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            guard let first = folded.first(where: { $0.isLetter || $0.isNumber }) else { return false }
            switch self {
            case .all: return true
            case .digits: return first.isNumber
            case .af: return ("a"..."f").contains(String(first))
            case .gl: return ("g"..."l").contains(String(first))
            case .mr: return ("m"..."r").contains(String(first))
            case .sz: return ("s"..."z").contains(String(first))
            }
        }
    }

    @State private var items: [MetaPreview] = []
    @State private var exhausted = false
    @State private var loading = false
    @State private var error: String?
    @State private var sort = Sort.original
    @State private var years = Years.all
    @State private var letters = Letters.all
    @State private var hideWithoutPoster = false
    @State private var shuffled: [String] = []
    @State private var skipMovies = 0
    @State private var skipSeries = 0

    private var filtering: Bool {
        sort != .original || years != .all || letters != .all || hideWithoutPoster
    }

    private var visible: [MetaPreview] {
        var list = items.filter {
            years.matches($0.year.flatMap(Int.init)) && letters.matches($0.name)
                && (!hideWithoutPoster || $0.poster != nil)
        }
        switch sort {
        case .original: break
        case .random:
            let order = Dictionary(shuffled.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
            list.sort { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
        case .titleAZ: list.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .titleZA: list.sort { $0.name.localizedStandardCompare($1.name) == .orderedDescending }
        case .newest: list.sort { ($0.year ?? "") > ($1.year ?? "") }
        case .oldest: list.sort { ($0.year ?? "9999") < ($1.year ?? "9999") }
        }
        return list
    }

    var body: some View {
        let list = visible
        ScrollView {
            if filtering {
                HStack {
                    Label("\(list.count) výsledků", systemImage: "line.3.horizontal.decrease.circle.fill")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if loading { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Zrušit") { clearFilters() }.font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.horizontal)
                .padding(.top, 8)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 12)], spacing: 18) {
                ForEach(Array(list.enumerated()), id: \.offset) { index, item in
                    NavigationLink(value: item) { PosterCard(item: item, width: nil) }
                        .buttonStyle(.plain)
                        .onAppear {
                            if index == list.count - 1 { Task { await loadMore() } }
                        }
                }
            }
            .padding()
            if loading && !filtering { ProgressView().padding() }
        }
        .overlay {
            if let error, items.isEmpty {
                ContentUnavailableView("Nelze načíst", systemImage: "exclamationmark.triangle", description: Text(error))
            } else if filtering && list.isEmpty && !loading {
                ContentUnavailableView("Nic neodpovídá filtrům", systemImage: "line.3.horizontal.decrease.circle")
            }
        }
        .background(Color.fuzeBackground)
        .navigationTitle(route.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { filterMenu }
        }
        .task { if items.isEmpty { await loadMore() } }
        .onChange(of: sort) { savePreferences() }
        .onChange(of: years) { savePreferences() }
        .onChange(of: letters) { savePreferences() }
        .onChange(of: hideWithoutPoster) { savePreferences() }
        // S filtrem se načte celý katalog (nejvýš 600 titulů), aby výsledky nebyly jen z první stránky.
        .task(id: filtering) {
            guard filtering else { return }
            // Pozor: když právě běží jiné načítání, loadMore hned skončí bez čekání – bez pauzy
            // by smyčka zablokovala hlavní vlákno (zaseknutí po uloženém řazení hned při otevření).
            var rounds = 0
            while !exhausted && items.count < 600 && !Task.isCancelled && rounds < 200 {
                rounds += 1
                if loading {
                    try? await Task.sleep(for: .milliseconds(150))
                    continue
                }
                let before = items.count
                await loadMore()
                if items.count == before && !exhausted {
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
        }
    }

    private var filterMenu: some View {
        Menu {
            Picker("Řadit podle", selection: Binding(get: { sort }, set: { value in
                if value == .random { shuffled = items.map(\.id).shuffled() }
                sort = value
            })) {
                ForEach(Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.inline)
            Picker("Filtr podle roku", selection: $years) {
                ForEach(Years.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.inline)
            Picker("Filtr podle názvu", selection: $letters) {
                ForEach(Letters.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.inline)
            Section("Zobrazení") {
                Toggle("Skrýt bez plakátu", isOn: $hideWithoutPoster)
            }
            if filtering {
                Button("Zrušit všechny filtry", systemImage: "xmark.circle", role: .destructive) { clearFilters() }
            }
        } label: {
            Image(systemName: filtering ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
        }
        .accessibilityLabel("Filtry")
    }

    private func clearFilters() {
        sort = .original
        years = .all
        letters = .all
        hideWithoutPoster = false
    }

    private func loadMore() async {
        guard !loading, !exhausted else { return }
        loading = true
        defer { loading = false }
        do {
            let page: [MetaPreview]
            if let tag = route.tag {
                let result = try await ThematicCatalog.page(tag, base: route.row.addon.base,
                                                            skipMovies: skipMovies, skipSeries: skipSeries)
                skipMovies += result.movies
                skipSeries += result.series
                page = result.items
            } else {
                page = try await AddonClient.catalog(base: route.row.addon.base, type: route.row.catalog.type,
                                                     id: route.row.catalog.id, search: route.search,
                                                     skip: items.isEmpty ? nil : items.count)
            }
            let known = Set(items.map(\.id))
            let fresh = page.filter { !known.contains($0.id) }
            if fresh.isEmpty || (route.tag == nil && !route.row.catalog.supportsSkip) { exhausted = true }
            items += fresh
            if sort == .random { shuffled += fresh.map(\.id).shuffled() }
        } catch {
            if Task.isCancelled { return }
            if items.isEmpty { self.error = error.localizedDescription }
            exhausted = true
        }
    }
}
