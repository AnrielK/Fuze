import SwiftUI

struct ContinueRow: View {
    @Environment(WatchStore.self) private var watch

    var body: some View {
        if !watch.entries.isEmpty {
            VStack(alignment: .leading) {
                Text("Pokračovat ve sledování").font(.headline).padding(.horizontal)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(watch.entries) { entry in
                            NavigationLink(value: entry.context) {
                                VStack(spacing: 6) {
                                    PosterCard(item: entry.context.item)
                                    ProgressView(value: min(entry.position / entry.duration, 1))
                                    Text(entry.context.title).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                                .frame(width: 120)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Odebrat", systemImage: "trash", role: .destructive) {
                                    watch.remove(entry.context)
                                }
                            }
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
    }
}
