import Foundation

enum Gender: String, Sendable, Hashable, Codable {
    case female, male
}

/// Postavy filmu a jejich rod (z TMDB) pro překlad jazykovým modelem: z nich pozná rod mluvčího
/// a osloveného.
struct CastGenders: Sendable {
    private(set) var characters: [(name: String, gender: Gender)] = []

    init(characters: [(name: String, gender: Gender)] = []) {
        self.characters = characters
    }

    var isEmpty: Bool { characters.isEmpty }
}
