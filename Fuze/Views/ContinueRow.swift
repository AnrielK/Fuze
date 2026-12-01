import SwiftUI

struct ContinueRow: View {
    @Environment(WatchStore.self) private var watch

    var body: some View {
        if !watch.entries.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(title: "Pokračovat ve sledování")
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(watch.entries) { entry in
                            NavigationLink(value: entry.context) { card(entry) }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("Odebrat", systemImage: "trash", role: .destructive) {
                                        watch.remove(entry.context)
                                    }
                                }
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .contentMargins(.horizontal, 16, for: .scrollContent)
            }
        }
    }

    private func card(_ entry: WatchEntry) -> some View {
        let item = entry.context.item
        return VStack(alignment: .leading, spacing: 6) {
            Color.clear
                .frame(width: 260, height: 146)
                .overlay {
                    AsyncImage(url: (item.background ?? item.poster).flatMap(URL.init(string:))) {
                        $0.resizable().scaledToFill()
                    } placeholder: {
                        Rectangle().fill(.white.opacity(0.08))
                            .overlay(Image(systemName: "play.fill").foregroundStyle(.secondary))
                    }
                }
                .overlay(alignment: .bottom) {
                    ProgressView(value: min(entry.position / max(entry.duration, 1), 1))
                        .tint(.white)
                        .padding(10)
                }
                .clipShape(.rect(cornerRadius: 16))
            Text(entry.context.title).font(.subheadline.weight(.medium)).lineLimit(1)
        }
        .frame(width: 260)
    }
}
