import Foundation
import Observation

struct Addon: Identifiable, Hashable {
    let base: String
    let manifest: Manifest
    var id: String { base }
}

@MainActor
@Observable
final class AddonStore {
    private static let key = "addonURLs"

    private(set) var urls: [String] = AddonStore.loadURLs()
    private(set) var addons: [Addon] = []
    private(set) var failures: [String: String] = [:]
    private(set) var isLoading = false

    func add(_ input: String) async throws {
        let base = try AddonClient.baseURL(from: input)
        let manifest = try await AddonClient.manifest(base: base)
        if !urls.contains(base) { urls.append(base) }
        save()
        addons.removeAll { $0.base == base }
        addons.append(Addon(base: base, manifest: manifest))
        sort()
        failures[base] = nil
    }

    func remove(_ base: String) {
        urls.removeAll { $0 == base }
        addons.removeAll { $0.base == base }
        failures[base] = nil
        save()
    }

    func reload() async {
        isLoading = true
        defer { isLoading = false }
        let results = await withTaskGroup(of: (String, Result<Manifest, Error>).self) { group in
            for base in urls {
                group.addTask {
                    do { return (base, .success(try await AddonClient.manifest(base: base))) }
                    catch { return (base, .failure(error)) }
                }
            }
            return await group.reduce(into: [(String, Result<Manifest, Error>)]()) { $0.append($1) }
        }
        for (base, result) in results where urls.contains(base) {
            switch result {
            case .success(let manifest):
                addons.removeAll { $0.base == base }
                addons.append(Addon(base: base, manifest: manifest))
                failures[base] = nil
            case .failure(let error):
                failures[base] = error.localizedDescription
            }
        }
        sort()
    }

    /// Metadata z prvního addonu, který je pro daný titul dodá.
    func meta(type: String, id: String) async -> MetaDetail? {
        for addon in addons where addon.manifest.handles("meta", type: type, id: id) {
            if let meta = try? await AddonClient.meta(base: addon.base, type: type, id: id) { return meta }
        }
        return nil
    }

    /// Zdroj pro následující díl od stejného addonu. Přednost má stejná `bingeGroup`
    /// (stejná kvalita a verze); bez shody se nic automaticky nevybírá.
    func nextPlayback(after playback: Playback) async -> Playback? {
        let context = playback.context
        guard context.item.type == "series", let group = playback.bingeGroup,
              let meta = await meta(type: context.item.type, id: context.item.id),
              let video = meta.episode(after: context.videoID),
              let streams = try? await AddonClient.streams(base: playback.addonBase,
                                                           type: context.item.type, id: video.id),
              let stream = streams.first(where: { $0.behaviorHints?.bingeGroup == group && $0.url != nil })
        else { return nil }
        let next = PlaybackContext(item: context.item, videoID: video.id, title: "\(meta.name) · \(video.label)")
        return Playback(stream: stream, addonBase: playback.addonBase, context: next)
    }

    /// Titulky ze všech addonů; preferované jazyky zařízení jsou první.
    func subtitles(type: String, id: String) async -> [SubtitleItem] {
        var result: [SubtitleItem] = []
        for addon in addons where addon.manifest.handles("subtitles", type: type, id: id) {
            result += (try? await AddonClient.subtitles(base: addon.base, type: type, id: id)) ?? []
        }
        let preferred = Locale.preferredLanguages.compactMap {
            Locale(identifier: $0).language.languageCode?.identifier
        }.map { Locale.current.localizedString(forLanguageCode: $0) ?? $0 }
        let rank = { (item: SubtitleItem) in preferred.firstIndex(of: item.languageName) ?? preferred.count }
        return result.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }

    private func sort() {
        addons.sort { (urls.firstIndex(of: $0.base) ?? 0) < (urls.firstIndex(of: $1.base) ?? 0) }
    }

    /// UserDefaults slouží jen k převodu ze starší verze a jako záloha, kdyby Keychain selhal
    /// (může se stát u některých způsobů podepsání).
    private static func loadURLs() -> [String] {
        // Záloha existuje jen po neúspěšném zápisu nebo ze starší verze, má tedy přednost.
        if let old = UserDefaults.standard.stringArray(forKey: key) {
            if let data = try? JSONEncoder().encode(old), Keychain.write(data, for: key) {
                UserDefaults.standard.removeObject(forKey: key)
            }
            return old
        }
        return Keychain.read(key).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
    }

    private func save() {
        if let data = try? JSONEncoder().encode(urls), Keychain.write(data, for: Self.key) {
            UserDefaults.standard.removeObject(forKey: Self.key)
        } else {
            UserDefaults.standard.set(urls, forKey: Self.key)
        }
    }
}
