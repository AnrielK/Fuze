import SwiftUI

struct LibraryView: View {
    @Environment(WatchlistStore.self) private var watchlist
    @Environment(WatchStore.self) private var watch
    @Environment(WebDAVStore.self) private var servers

    private enum Shelf: String, CaseIterable {
        case continuing = "Rozkoukané"
        case movies = "Filmy"
        case series = "Seriály"

        var symbol: String {
            switch self {
            case .continuing: "play.circle"
            case .movies: "film"
            case .series: "tv"
            }
        }
    }

    @State private var shelf = Shelf.continuing
    @State private var addingServer = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    files
                    chips
                    content
                }
                .padding(.vertical)
            }
            .background(Color.fuzeBackground)
            .navigationTitle("Knihovna")
            .toolbar {
                Button("Přidat server", systemImage: "plus") { addingServer = true }
            }
            .sheet(isPresented: $addingServer) { AddServerView() }
            .navigationDestination(for: Folder.self) { WebDAVFolderView(folder: $0) }
            .fuzeDestinations()
        }
    }

    private var files: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Soubory").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(servers.servers) { server in
                        NavigationLink(value: Folder(server: server, url: server.url, title: server.name)) {
                            tile(server.name, symbol: "externaldrive.fill", detail: server.url.host())
                        }
                        .buttonStyle(.plain)
                    }
                    Button { addingServer = true } label: { tile("Přidat server", symbol: "plus", detail: nil) }
                        .buttonStyle(.plain)
                }
            }
            .scrollIndicators(.hidden)
            .contentMargins(.horizontal, 16, for: .scrollContent)
        }
    }

    private func tile(_ title: String, symbol: String, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            RoundedRectangle(cornerRadius: 14)
                .fill(.white.opacity(0.07))
                .frame(width: 110, height: 150)
                .overlay { Image(systemName: symbol).font(.title).foregroundStyle(.secondary) }
            Text(title).font(.footnote.weight(.medium)).lineLimit(1)
            if let detail { Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
        }
        .frame(width: 110)
    }

    private var chips: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(Shelf.allCases, id: \.self) { item in
                    Button {
                        withAnimation(.snappy) { shelf = item }
                    } label: {
                        Label(item.rawValue, systemImage: item.symbol)
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .foregroundStyle(shelf == item ? .black : .white)
                            .background(shelf == item ? AnyShapeStyle(.white) : AnyShapeStyle(.white.opacity(0.1)), in: .capsule)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, 16, for: .scrollContent)
    }

    @ViewBuilder
    private var content: some View {
        switch shelf {
        case .continuing:
            if watch.entries.isEmpty {
                empty("Zatím nic rozkoukaného", symbol: "play.circle",
                      detail: "Film nebo díl se sem dostane, když ho zavřeš po víc než 30 sekundách a před koncem.")
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 14)], spacing: 16) {
                    ForEach(watch.entries) { entry in
                        let item = WidgetItem(preview: entry.context.item, context: entry.context,
                                              progress: min(entry.position / max(entry.duration, 1), 1),
                                              label: entry.context.title)
                        ItemLink(item: item) { WideCard(item: item) }
                            .contextMenu {
                                Button("Odebrat", systemImage: "trash", role: .destructive) { watch.remove(entry.context) }
                            }
                    }
                }
                .padding(.horizontal)
            }
        case .movies, .series:
            let type = shelf == .movies ? "movie" : "series"
            let items = watchlist.items.filter { $0.type == type }
            if items.isEmpty {
                empty(shelf == .movies ? "Žádné uložené filmy" : "Žádné uložené seriály", symbol: "bookmark",
                      detail: "Tituly přidáš ikonou záložky v detailu.")
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 12)], spacing: 18) {
                    ForEach(items, id: \.self) { item in
                        NavigationLink(value: item) { PosterCard(item: item, width: nil) }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Odebrat ze seznamu", systemImage: "bookmark.slash", role: .destructive) {
                                    watchlist.toggle(item)
                                }
                            }
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    private func empty(_ title: String, symbol: String, detail: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 40)).foregroundStyle(.tertiary)
            Text(title).font(.headline)
            Text(detail).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 32)
        .padding(.top, 40)
    }
}
