import SwiftUI

struct LibraryView: View {
    @Environment(WatchlistStore.self) private var watchlist
    @Environment(WatchStore.self) private var watch

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    NavigationLink {
                        WebDAVView()
                    } label: {
                        Label("Soubory na serverech (WebDAV)", systemImage: "externaldrive.connected.to.line.below")
                            .font(.headline)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                            .background(.white.opacity(0.06), in: .rect(cornerRadius: 18))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal)

                    WidgetView(widget: HomeWidget(id: "library-continue", style: .wide, source: .continueWatching))

                    VStack(alignment: .leading, spacing: 12) {
                        SectionHeader(title: "Můj seznam")
                        if watchlist.items.isEmpty {
                            Text("Tituly přidáš ikonou záložky v detailu.")
                                .font(.subheadline).foregroundStyle(.secondary).padding(.horizontal)
                        } else {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 12)], spacing: 18) {
                                ForEach(watchlist.items, id: \.self) { item in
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
                .padding(.vertical)
            }
            .background(Color.fuzeBackground)
            .navigationTitle("Knihovna")
            .fuzeDestinations()
        }
    }
}
