import SwiftUI

struct CastRow: View {
    let cast: [TMDBPerson]

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(cast) { person in
                    VStack(spacing: 4) {
                        AsyncImage(url: person.photo) { $0.resizable().scaledToFill() } placeholder: {
                            Circle().fill(.quaternary).overlay(Image(systemName: "person.fill"))
                        }
                        .frame(width: 64, height: 64)
                        .clipShape(.circle)
                        Text(person.name).font(.caption2).lineLimit(1)
                        if let role = person.role {
                            Text(role).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .frame(width: 80)
                }
            }
        }
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, 16, for: .scrollContent)
    }
}
