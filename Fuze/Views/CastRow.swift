import SwiftUI

struct CastRow: View {
    let cast: [TMDBPerson]
    /// Herce z addonu (jen jména) nelze otevřít.
    var linked = true

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(cast, id: \.rowID) { person in
                    NavigationLink(value: person) {
                    VStack(spacing: 4) {
                        Color.clear
                            .frame(width: 96, height: 128)
                            .overlay { RemoteImage(url: person.photo, symbol: "person.fill") }
                            .clipShape(.rect(cornerRadius: 14))
                        Text(person.name).font(.caption.weight(.medium)).lineLimit(1)
                        if let role = person.role {
                            Text(role).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .frame(width: 96)
                    }
                    .buttonStyle(.plain)
                    .disabled(!linked || !person.linked)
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
                    Text(title).font(.headline)
                    Image(systemName: "chevron.down")
                        .font(.subheadline.bold())
                        .rotationEffect(.degrees(open ? 0 : -90))
                    if let note {
                        Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(.white.opacity(0.1), in: .capsule)
                .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1))
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .padding(.horizontal)
            if open { content() }
        }
    }
}

/// Sekce s výběrem v nadpisu (kapsle s nabídkou): druh videí, profese lidí apod.
struct PickerSection<Content: View>: View {
    let options: [(id: String, title: String)]
    @Binding var selection: String
    @ViewBuilder let content: () -> Content

    private var title: String { options.first { $0.id == selection }?.title ?? options.first?.title ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Menu {
                Picker("Výběr", selection: $selection) {
                    ForEach(options, id: \.id) { Text($0.title).tag($0.id) }
                }
            } label: {
                HStack(spacing: 8) {
                    Text(title).font(.headline)
                    Image(systemName: "chevron.down").font(.subheadline.bold())
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(.white.opacity(0.1), in: .capsule)
                .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1))
                .contentShape(.capsule)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .disabled(options.count < 2)
            .padding(.horizontal)
            content()
        }
    }
}

/// Sekce s prostým nadpisem a šedou poznámkou.
struct PlainSection<Content: View>: View {
    let title: String
    var note: String?
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).font(.title3.bold())
                if let note { Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            .padding(.horizontal)
            content()
        }
    }
}
