import Foundation
import Observation

/// Co se právě přehrává; z toho se skládá i záznam pro pokračování.
struct PlaybackContext: Codable, Hashable {
    let item: MetaPreview
    let videoID: String
    let title: String
    /// U dílu série; Trakt podle toho pozná, o který díl jde.
    var season: Int? = nil
    var episode: Int? = nil

    var key: String { "\(item.type)|\(videoID)" }

    /// Stejný titul pod různými id (Stream Cinema dřív `scc:<oid>:tt…`, teď `scc:<oid>`;
    /// Trakt podle IMDb) má stejný klíč: IMDb id, jinak id bez zašitého tt.
    var canonicalKey: String {
        let base = TMDBClient.imdbID(in: item.id)
            ?? item.id.split(separator: ":").filter { !($0.hasPrefix("tt") && $0.dropFirst(2).allSatisfy(\.isNumber)) }
                .joined(separator: ":")
        return "\(item.type)|\(base)|\(season ?? -1)|\(episode ?? -1)"
    }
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

    /// Zhlédnuté a rozkoukané z Traktu.
    private static let remoteWatchedKey = "traktWatched"
    private static let remoteEntriesKey = "traktPlayback"
    private(set) var remoteWatched = Set(UserDefaults.standard.stringArray(forKey: WatchStore.remoteWatchedKey) ?? [])
    private(set) var remoteEntries: [WatchEntry] = UserDefaults.standard.data(forKey: WatchStore.remoteEntriesKey)
        .flatMap { try? JSONDecoder().decode([WatchEntry].self, from: $0) } ?? []
    /// Ruční změna zhlédnutí, aby se mohla poslat na Trakt.
    @ObservationIgnored var onManualChange: ((PlaybackContext, Bool) -> Void)?

    init() {
        let data = UserDefaults.standard.data(forKey: WatchStore.key)
        entries = Self.unique(data.flatMap { try? JSONDecoder().decode([WatchEntry].self, from: $0) } ?? [])
    }

    /// Každý titul jen jednou (nejnovější záznam).
    static func unique(_ list: [WatchEntry]) -> [WatchEntry] {
        var seen = Set<String>()
        return list.sorted { $0.updated > $1.updated }.filter { seen.insert($0.context.canonicalKey).inserted }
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
        entries.removeAll { $0.id == context.key || $0.context.canonicalKey == context.canonicalKey }
        entries.insert(WatchEntry(context: context, position: position, duration: duration, updated: .now), at: 0)
        entries = Array(entries.prefix(50))
        save()
    }

    func isWatched(_ context: PlaybackContext) -> Bool {
        watched.contains(context.key) || TraktTarget(context).map { remoteWatched.contains($0.key) } == true
    }

    /// Dokoukáno v přehrávači; na Trakt to pošle scrobble.
    func markWatched(_ context: PlaybackContext) {
        apply(true, context)
        remove(context)
    }

    func setWatched(_ value: Bool, _ context: PlaybackContext) {
        apply(value, context)
        onManualChange?(context, value)
    }

    private func apply(_ value: Bool, _ context: PlaybackContext) {
        if value { watched.insert(context.key) } else { watched.remove(context.key) }
        UserDefaults.standard.set(Array(watched), forKey: Self.watchedKey)
        if let target = TraktTarget(context) {
            if value { remoteWatched.insert(target.key) } else { remoteWatched.remove(target.key) }
            remoteEntries.removeAll { $0.id == context.key }
            saveRemote()
        }
    }

    func setRemote(watched keys: Set<String>, entries: [WatchEntry]) {
        remoteWatched = keys
        remoteEntries = entries
        saveRemote()
    }

    /// Rozkoukaná část z Traktu (0–1), pokud v zařízení není vlastní pozice.
    func remoteProgress(for context: PlaybackContext) -> Double? {
        guard position(for: context) == 0, let entry = remoteEntries.first(where: { $0.id == context.key }),
              entry.duration > 0 else { return nil }
        let fraction = entry.position / entry.duration
        return fraction > 0.01 && fraction < 0.95 ? fraction : nil
    }

    private func saveRemote() {
        UserDefaults.standard.set(Array(remoteWatched), forKey: Self.remoteWatchedKey)
        UserDefaults.standard.set(try? JSONEncoder().encode(remoteEntries), forKey: Self.remoteEntriesKey)
    }

    func removeAll() {
        entries = []
        save()
    }

    func remove(_ context: PlaybackContext) {
        entries.removeAll { $0.id == context.key || $0.context.canonicalKey == context.canonicalKey }
        save()
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(entries), forKey: Self.key)
    }
}
