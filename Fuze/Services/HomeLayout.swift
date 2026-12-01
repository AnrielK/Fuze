import SwiftUI
import Observation

/// Pořadí, viditelnost řad a katalog pro hlavní banner.
@MainActor
@Observable
final class HomeLayout {
    static let none = "-"
    private static let orderKey = "homeOrder"
    private static let hiddenKey = "homeHidden"
    private static let heroKey = "homeHero"

    private(set) var order: [String] = UserDefaults.standard.stringArray(forKey: HomeLayout.orderKey) ?? []
    private(set) var hidden = Set(UserDefaults.standard.stringArray(forKey: HomeLayout.hiddenKey) ?? [])
    private(set) var heroID: String? = UserDefaults.standard.string(forKey: HomeLayout.heroKey)

    func arranged(_ rows: [HomeRow]) -> [HomeRow] {
        rows.enumerated().sorted { a, b in
            let first = order.firstIndex(of: a.element.id) ?? Int.max
            let second = order.firstIndex(of: b.element.id) ?? Int.max
            return (first, a.offset) < (second, b.offset)
        }
        .map(\.element)
    }

    /// Bez volby se použije první viditelná řada.
    func hero(in visible: [HomeRow]) -> HomeRow? {
        if heroID == Self.none { return nil }
        return visible.first { $0.id == heroID } ?? visible.first
    }

    func move(_ rows: [HomeRow], from source: IndexSet, to destination: Int) {
        var ids = arranged(rows).map(\.id)
        ids.move(fromOffsets: source, toOffset: destination)
        order = ids
        UserDefaults.standard.set(order, forKey: Self.orderKey)
    }

    func setVisible(_ visible: Bool, _ id: String) {
        if visible { hidden.remove(id) } else { hidden.insert(id) }
        UserDefaults.standard.set(Array(hidden), forKey: Self.hiddenKey)
    }

    func setHero(_ id: String?) {
        heroID = id
        UserDefaults.standard.set(id, forKey: Self.heroKey)
    }

    func reset() {
        order = []
        hidden = []
        heroID = nil
        [Self.orderKey, Self.hiddenKey, Self.heroKey].forEach(UserDefaults.standard.removeObject(forKey:))
    }
}
