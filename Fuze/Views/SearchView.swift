import SwiftUI

struct SearchView: View {
    @Environment(AddonStore.self) private var store
    @Environment(TMDBSettings.self) private var tmdb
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
                    ContentUnavailableView("Hledej", systemImage: "magnifyingglass",
                                           description: Text(tmdb.client == nil ? "Filmy a seriály z addonů."
                                                             : "Filmy, seriály a herce."))
                } else if !searching && searched == query && movies.isEmpty && series.isEmpty && other.isEmpty && people.isEmpty {
                    ContentUnavailableView.search(text: text)
                }
            }
            .background(Color.fuzeBackground)
            .navigationTitle("Hledat")
            .searchable(text: $text, prompt: "Filmy, seriály, herci")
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

        var seen = Set<String>()
        let unique = found.filter { seen.insert("\($0.type)|\($0.id)").inserted }
        // Výsledky addonů mají přednost; TMDB doplní, když addony nic nenajdou.
        let addonMovies = unique.filter { $0.type == "movie" }
        let addonSeries = unique.filter { $0.type == "series" }
        movies = addonMovies.isEmpty ? (extraMovies ?? []) : addonMovies
        series = addonSeries.isEmpty ? (extraSeries ?? []) : addonSeries
        other = unique.filter { $0.type != "movie" && $0.type != "series" }
        people = persons ?? []
        searched = query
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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .top, spacing: 16) {
                    FramedImage(url: person.photo, corner: 16).frame(width: 120)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(person.name).font(.title2.bold())
                        if let role = person.role { Text(role).font(.subheadline).foregroundStyle(.secondary) }
                        if let born = details?.born { Text("Narozen(a) \(born)").font(.caption).foregroundStyle(.secondary) }
                        if let place = details?.place { Text(place).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                .padding(.horizontal)
                if let bio = details?.biography {
                    Text(bio).font(.footnote).lineLimit(expanded ? nil : 5)
                        .padding(.horizontal)
                        .onTapGesture { withAnimation { expanded.toggle() } }
                }
                if let error { Text(error).font(.caption).foregroundStyle(.secondary).padding(.horizontal) }
                if let credits = details?.credits, !credits.isEmpty {
                    SectionHeader(title: "Filmografie")
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 12)], spacing: 18) {
                        ForEach(credits, id: \.self) { item in
                            NavigationLink(value: item) { PosterCard(item: item, width: nil) }.buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                } else if details == nil && error == nil {
                    ProgressView().frame(maxWidth: .infinity)
                }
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
}
