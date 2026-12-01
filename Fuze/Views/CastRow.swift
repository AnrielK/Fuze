import SwiftUI

struct CastRow: View {
    let cast: [TMDBPerson]

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(cast) { person in
                    VStack(spacing: 4) {
                        Color.clear
                            .frame(width: 104, height: 138)
                            .overlay { RemoteImage(url: person.photo, symbol: "person.fill") }
                            .clipShape(.rect(cornerRadius: 14))
                        Text(person.name).font(.caption.weight(.medium)).lineLimit(1)
                        if let role = person.role {
                            Text(role).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .frame(width: 104)
                }
            }
        }
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, 16, for: .scrollContent)
    }
}

/// Sekce s nadpisem v kapsli, kterou lze sbalit.
struct CollapsibleSection<Content: View>: View {
    let title: String
    var note: String?
    @ViewBuilder let content: () -> Content
    @State private var open = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button {
                withAnimation(.snappy) { open.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Text(title).font(.title3.bold())
                    Image(systemName: "chevron.down")
                        .font(.subheadline.bold())
                        .rotationEffect(.degrees(open ? 0 : -90))
                    if let note {
                        Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(.white.opacity(0.08), in: .capsule)
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .padding(.horizontal)
            if open { content() }
        }
    }
}
