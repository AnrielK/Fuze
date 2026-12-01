import Foundation
import Observation

/// Co se právě přehrává; z toho se skládá i záznam pro pokračování.
struct PlaybackContext: Codable, Hashable {
    let item: MetaPreview
    let videoID: String
    let title: String

    var key: String { "\(item.type)|\(videoID)" }
}

extension PlaybackContext: Identifiable {
    var id: String { key }
}

struct WatchEntry: Codable, Hashable, Identifiable {
    let context: PlaybackContext
    var position: Double
    var duration: Double
    var updated: Date
    var id: String { context.key }
}

/// Ukládá se jen pozice, ne adresa streamu: odkazy z addonů často vyprší.
@MainActor
@Observable
final class WatchStore {
    private static let key = "watchEntries"
    private(set) var entries: [WatchEntry]
    private static let watchedKey = "watchedKeys"
    private(set) var watched = Set(UserDefaults.standard.stringArray(forKey: WatchStore.watchedKey) ?? [])

    init() {
        let data = UserDefaults.standard.data(forKey: WatchStore.key)
        entries = data.flatMap { try? JSONDecoder().decode([WatchEntry].self, from: $0) } ?? []
    }

    func position(for context: PlaybackContext) -> Double {
        entries.first { $0.id == context.key }?.position ?? 0
    }

    func update(_ context: PlaybackContext, position: Double, duration: Double) {
        // Krátká ukázka ani začátek filmu se nezapisují; po 90 % se bere jako dokoukáno.
        guard duration > 60, position > 30 else { return }
        guard position < duration * 0.9 else {
            markWatched(context)
            return
        }
        entries.removeAll { $0.id == context.key }
        entries.insert(WatchEntry(context: context, position: position, duration: duration, updated: .now), at: 0)
        entries = Array(entries.prefix(50))
        save()
    }

    func isWatched(_ context: PlaybackContext) -> Bool { watched.contains(context.key) }

    func markWatched(_ context: PlaybackContext) {
        setWatched(true, context)
        remove(context)
    }

    func setWatched(_ value: Bool, _ context: PlaybackContext) {
        if value { watched.insert(context.key) } else { watched.remove(context.key) }
        UserDefaults.standard.set(Array(watched), forKey: Self.watchedKey)
    }

    func removeAll() {
        entries = []
        save()
    }

    func remove(_ context: PlaybackContext) {
        entries.removeAll { $0.id == context.key }
        save()
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(entries), forKey: Self.key)
    }
}
