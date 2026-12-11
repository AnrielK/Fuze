import SwiftUI

struct SearchView: View {
    @Environment(AddonStore.self) private var store
    @Environment(TMDBSettings.self) private var tmdb
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var text = ""
    @State private var movies: [MetaPreview] = []
    @State private var series: [MetaPreview] = []
    @State private var other: [MetaPreview] = []
    @State private var people: [TMDBPerson] = []
    @State private var searching = false
    @State private var searched = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    section("Filmy", movies)
                    section("Seriály", series)
                    section("Ostatní", other)
                    if !people.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            SectionHeader(title: "Lidé")
                            ScrollView(.horizontal) {
                                LazyHStack(alignment: .top, spacing: 14) {
                                    ForEach(people) { person in
                                        NavigationLink(value: person) { PersonCard(person: person) }.buttonStyle(.plain)
                                    }
                                }
                            }
                            .scrollIndicators(.hidden)
                            .contentMargins(.horizontal, 16, for: .scrollContent)
                        }
                    }
                }
                .padding(.vertical)
            }
            .overlay {
                if searching && movies.isEmpty && series.isEmpty && people.isEmpty {
                    ProgressView()
                } else if text.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "magnifyingglass").font(.system(size: 44))
                        Text(tmdb.client == nil ? "Napiš název filmu nebo seriálu…" : "Napiš název filmu, seriálu nebo jméno herce…")
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 40)
                } else if !searching && searched == query && movies.isEmpty && series.isEmpty && other.isEmpty && people.isEmpty {
                    ContentUnavailableView.search(text: text)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            // Navigace jinak kreslí vlastní neprůhledné pozadí přes pozadí okna.
            .containerBackground(.clear, for: .navigation)
            .navigationTitle("Hledat")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Zavřít", systemImage: "xmark") { dismiss() }
                }
            }
            // Pole pro hledání dole, na dosah palce.
            // Při psaní se pole roztáhne a vedle se ukáže kulaté tlačítko pro skrytí klávesnice;
            // bez klávesnice je užší a víc odsazené (jako ve Fusion).
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 10) {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Hledat…", text: $text)
                            .focused($focused)
                            .submitLabel(.search)
                            .autocorrectionDisabled()
                        if !text.isEmpty {
                            // Kulatý bílý křížek (jako v systémových vyhledávacích polích).
                            Button { text = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.black, .white)
                                    .font(.system(size: 20))
                                    .frame(width: 30, height: 30)
                                    .contentShape(.circle)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Smazat")
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 46)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .overlay(Capsule().stroke(.white.opacity(0.25)))
                    .contentShape(.capsule)
                    .onTapGesture { focused = true }
                    if focused {
                        Button {
                            focused = false
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 18, weight: .semibold))
                                .frame(width: 46, height: 46)
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .overlay(Circle().stroke(.white.opacity(0.25)))
                        .accessibilityLabel("Skrýt klávesnici")
                        .transition(.scale.combined(with: .opacity))
                    }
                }
                .padding(.horizontal, focused ? 8 : 26)
                .padding(.bottom, 8)
                .animation(.smooth(duration: 0.25), value: focused)
            }
            .onAppear { focused = true }
            // Hledá se průběžně, krátce po dopsání.
            .task(id: query) {
                guard query.count >= 2 else { clear(); return }
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled else { return }
                await search(query)
            }
            .fuzeDestinations()
        }
    }

    private var query: String { text.trimmingCharacters(in: .whitespaces) }

    @ViewBuilder
    private func section(_ title: String, _ items: [MetaPreview]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(title: title)
                ClassicRow(items: items.map { WidgetItem(preview: $0) })
            }
        }
    }

    private func clear() {
        movies = []; series = []; other = []; people = []
        searched = ""
    }

    private func search(_ query: String) async {
        searching = true
        defer { searching = false }
        var found: [MetaPreview] = []
        let rows = store.addons.flatMap { addon in
            addon.manifest.catalogs.filter(\.supportsSearch).map { HomeRow(addon: addon, catalog: $0) }
        }
        await withTaskGroup(of: [MetaPreview].self) { group in
            for row in rows {
                group.addTask {
                    (try? await AddonClient.catalog(base: row.addon.base, type: row.catalog.type,
                                                    id: row.catalog.id, search: query)) ?? []
                }
            }
            for await list in group { found += list }
        }
        let client = tmdb.client
        async let tmdbMovies = Self.tmdb { try await client?.searchTitles(query, series: false) }
        async let tmdbSeries = Self.tmdb { try await client?.searchTitles(query, series: true) }
        async let tmdbPeople = Self.tmdb { try await client?.searchPeople(query) }
        let (extraMovies, extraSeries, persons) = await (tmdbMovies, tmdbSeries, tmdbPeople)
        guard !Task.isCancelled else { return }

        let unique = Self.deduplicated(found)
        // Výsledky addonů mají přednost; TMDB doplní, když addony nic nenajdou.
        let addonMovies = unique.filter { $0.type == "movie" }
        let addonSeries = unique.filter { $0.type == "series" }
        movies = addonMovies.isEmpty ? (extraMovies ?? []) : addonMovies
        series = addonSeries.isEmpty ? (extraSeries ?? []) : addonSeries
        other = unique.filter { $0.type != "movie" && $0.type != "series" }
        people = persons ?? []
        searched = query
    }

    /// Stejný titul z více doplňků (databáze Stream Cinema `scc:…`, TMDB/Cinemeta `tt…`, `tmdb:…`)
    /// jen jednou. Shoda podle IMDb ID, jinak podle názvu a roku; přednost má záznam z databáze.
    private static func deduplicated(_ items: [MetaPreview]) -> [MetaPreview] {
        let ordered = items.enumerated().sorted { a, b in
            let sccA = a.element.id.hasPrefix("scc:"), sccB = b.element.id.hasPrefix("scc:")
            return sccA != sccB ? sccA : a.offset < b.offset
        }.map(\.element)
        var seen = Set<String>()
        var kept: [(index: Int, item: MetaPreview)] = []
        for item in ordered {
            var keys = ["\(item.type)|id|\(item.id)"]
            if let imdb = item.id.hasPrefix("tt") ? String(item.id.prefix { $0 != ":" }) : IMDbRegistry.lookup(item.id) {
                keys.append("\(item.type)|imdb|\(imdb)")
            }
            let name = item.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .filter { $0.isLetter || $0.isNumber }
            if !name.isEmpty { keys.append("\(item.type)|name|\(name)|\(item.year ?? "")") }
            guard !keys.contains(where: seen.contains) else { continue }
            seen.formUnion(keys)
            kept.append((items.firstIndex(of: item) ?? 0, item))
        }
        // Původní pořadí výsledků zůstává.
        return kept.sorted { $0.index < $1.index }.map(\.item)
    }

    private static func tmdb<T>(_ work: () async throws -> T?) async -> T? {
        try? await work()
    }
}

struct PersonCard: View {
    let person: TMDBPerson

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            FramedImage(url: person.photo, corner: 14)
                .overlay { if person.photo == nil { Image(systemName: "person.fill").font(.largeTitle).foregroundStyle(.tertiary) } }
            Text(person.name).font(.footnote.weight(.medium)).lineLimit(1)
            Text(person.role ?? " ").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(width: 125)
    }
}

struct PersonView: View {
    @Environment(TMDBSettings.self) private var tmdb
    let person: TMDBPerson
    @State private var details: TMDBClient.PersonDetails?
    @State private var error: String?
    @State private var expanded = false
    @State private var media = "all"
    @State private var department = "all"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                photos
                if let bio = details?.biography { biography(bio) }
                if let details { info(details) }
                if let error { Text(error).font(.caption).foregroundStyle(.secondary).padding(.horizontal) }
                if let known = details?.knownFor, !known.isEmpty { knownFor(known) }
                if let credits = details?.credits, !credits.isEmpty { filmography(credits) }
                if details == nil && error == nil { ProgressView().frame(maxWidth: .infinity).padding(.top, 40) }
            }
            .padding(.vertical)
        }
        .background(Color.fuzeBackground)
        .navigationTitle(person.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard details == nil, let client = tmdb.client else { return }
            do { details = try await client.person(person.id) } catch { self.error = error.localizedDescription }
        }
    }

    private var photos: some View {
        let urls = details?.photos.isEmpty == false ? details!.photos : [person.photo].compactMap { $0 }
        return ScrollView(.horizontal) {
            LazyHStack(spacing: 12) {
                ForEach(urls, id: \.self) { url in
                    FramedImage(url: url, corner: 16)
                        .frame(width: 150)
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.12)))
                }
                if urls.isEmpty {
                    RoundedRectangle(cornerRadius: 16).fill(.white.opacity(0.07)).frame(width: 150, height: 225)
                        .overlay { Image(systemName: "person.fill").font(.largeTitle).foregroundStyle(.tertiary) }
                }
            }
        }
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, 16, for: .scrollContent)
    }

    private func biography(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text).font(.footnote).lineLimit(expanded ? nil : 3)
            Button {
                withAnimation { expanded.toggle() }
            } label: {
                Label(expanded ? "Zobrazit méně" : "Zobrazit více", systemImage: expanded ? "chevron.up" : "chevron.down")
                    .labelStyle(TrailingIcon())
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal)
    }

    private func info(_ details: TMDBClient.PersonDetails) -> some View {
        var rows: [(String, String)] = []
        if let department = details.department ?? person.role { rows.append(("Obor", department)) }
        if let born = details.birthday {
            var text = born.formatted(date: .long, time: .omitted)
            let end = details.deathday ?? .now
            if let years = Calendar.current.dateComponents([.year], from: born, to: end).year {
                text += details.deathday == nil ? " (\(years) let)" : ""
            }
            rows.append(("Narozen(a)", text))
        }
        if let died = details.deathday { rows.append(("Zemřel(a)", died.formatted(date: .long, time: .omitted))) }
        if let place = details.place { rows.append(("Místo narození", place)) }
        if !details.aliases.isEmpty { rows.append(("Také známý jako", details.aliases.joined(separator: ", "))) }
        if let imdb = details.imdbID { rows.append(("IMDb", imdb)) }
        return EditorCard {
            VStack(alignment: .leading, spacing: 0) {
                Text("Osobní údaje").font(.headline).padding(.bottom, 8)
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    if index > 0 { Divider() }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.0).font(.subheadline.weight(.semibold))
                        Text(row.1).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 8)
                }
            }
        }
        .padding(.horizontal)
    }

    private func knownFor(_ credits: [TMDBClient.Credit]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Známý díky").font(.title3.bold()).padding(.horizontal)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(credits) { credit in
                        NavigationLink(value: credit.preview) {
                            VStack(alignment: .leading, spacing: 4) {
                                FramedImage(url: credit.backdrop, ratio: 16 / 9, corner: 16)
                                Text(credit.preview.name).font(.footnote.weight(.medium)).lineLimit(1)
                                Text(credit.year.map(String.init) ?? " ").font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(width: 240)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .contentMargins(.horizontal, 16, for: .scrollContent)
        }
    }

    private func filmography(_ credits: [TMDBClient.Credit]) -> some View {
        let departments = Array(Set(credits.map(\.department))).sorted()
        let filtered = credits.filter {
            (media == "all" || $0.preview.type == media) && (department == "all" || $0.department == department)
        }
        // Každý titul jednou, se všemi profesemi a rolemi; od nejnovějších.
        let titles = Self.merge(filtered)
        let years = Dictionary(grouping: titles) { $0.main.year ?? 0 }
        let order = years.keys.sorted(by: >)
        return VStack(alignment: .leading, spacing: 14) {
            Text("Filmografie").font(.title3.bold()).padding(.horizontal)
            HStack(spacing: 10) {
                filterMenu(media == "all" ? "Vše" : media == "movie" ? "Filmy" : "Seriály") {
                    Picker("Typ", selection: $media) {
                        Text("Vše").tag("all")
                        Text("Filmy").tag("movie")
                        Text("Seriály").tag("series")
                    }
                }
                filterMenu(department == "all" ? "Všechny obory" : TMDBPerson.department(department)) {
                    Picker("Obor", selection: $department) {
                        Text("Všechny obory").tag("all")
                        ForEach(departments, id: \.self) { Text(TMDBPerson.department($0)).tag($0) }
                    }
                }
            }
            .padding(.horizontal)
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(order, id: \.self) { year in
                    HStack(alignment: .top, spacing: 12) {
                        Text(year == 0 ? "—" : String(year))
                            .font(.title3.bold().monospacedDigit())
                            .frame(width: 58, alignment: .leading)
                        VStack(spacing: 10) {
                            ForEach(years[year] ?? []) { creditRow($0) }
                        }
                    }
                }
            }
            .padding(.horizontal)
            if filtered.isEmpty {
                Text("Nic neodpovídá filtru.").font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
            }
        }
    }

    private func filterMenu<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        Menu {
            content()
        } label: {
            HStack(spacing: 4) {
                Text(title)
                Image(systemName: "chevron.down").font(.caption.weight(.bold))
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
        }
        // Skleněná kapsle s okrajem jako ostatní tlačítka; bez vlastního pozadí, které přetékalo.
        .menuStyle(.button)
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
    }

    /// Titul s více rolemi (herec, scénárista, producent…) jako jedna položka.
    private struct TitleCredits: Identifiable {
        let main: TMDBClient.Credit
        var departments: [String]
        var roles: [String]
        var episodes: Int?
        var id: String { "\(main.preview.type)|\(main.preview.id)" }
    }

    private static func merge(_ credits: [TMDBClient.Credit]) -> [TitleCredits] {
        var order: [String] = []
        var titles: [String: TitleCredits] = [:]
        for credit in credits {
            let key = "\(credit.preview.type)|\(credit.preview.id)"
            if var entry = titles[key] {
                if !entry.departments.contains(credit.department) { entry.departments.append(credit.department) }
                if let role = credit.role, !role.isEmpty, !entry.roles.contains(role) { entry.roles.append(role) }
                if let episodes = credit.episodes { entry.episodes = max(entry.episodes ?? 0, episodes) }
                titles[key] = entry
            } else {
                order.append(key)
                titles[key] = TitleCredits(main: credit, departments: [credit.department],
                                           roles: credit.role.flatMap { $0.isEmpty ? nil : [$0] } ?? [],
                                           episodes: credit.episodes)
            }
        }
        return order.compactMap { titles[$0] }.map { entry in
            var sorted = entry
            // Herectví první, pak podle pořadí profesí.
            sorted.departments.sort {
                (TMDBPerson.departmentOrder.firstIndex(of: $0) ?? 98) < (TMDBPerson.departmentOrder.firstIndex(of: $1) ?? 98)
            }
            return sorted
        }
    }

    private func creditRow(_ title: TitleCredits) -> some View {
        let credit = title.main
        return NavigationLink(value: credit.preview) {
            HStack(alignment: .top, spacing: 12) {
                FramedImage(url: credit.preview.poster.flatMap(URL.init(string:)), corner: 10).frame(width: 64)
                VStack(alignment: .leading, spacing: 3) {
                    Text(credit.preview.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                    let parts = [title.departments.map(TMDBPerson.department).joined(separator: ", "),
                                 credit.preview.type == "series" ? "Seriál" : "Film",
                                 title.episodes.map { "\($0) dílů" }].compactMap { $0 }
                    Text(parts.joined(separator: " • ")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    if let rating = credit.rating, rating > 0 {
                        Text("Hodnocení \(rating.formatted(.number.precision(.fractionLength(1))))  \((credit.votes ?? 0).formatted(.number.notation(.compactName))) hlasů")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !title.roles.isEmpty { Text(title.roles.joined(separator: " · ")).font(.caption).lineLimit(3) }
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(.white.opacity(0.05), in: .rect(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.22)))
        }
        .buttonStyle(.plain)
    }
}

private struct TrailingIcon: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.title
            configuration.icon
        }
    }
}
