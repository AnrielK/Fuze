import Foundation
import Observation
import CryptoKit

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

    /// Uložené manifesty zpřístupní addony hned po spuštění, i když server teprve startuje.
    init() {
        addons = urls.compactMap { base in
            guard let data = try? Data(contentsOf: Self.cacheFile(base)),
                  let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { return nil }
            return Addon(base: base, manifest: manifest)
        }
    }

    private static func cacheFile(_ base: String) -> URL {
        // Adresa může obsahovat token, v názvu souboru je proto jen její otisk.
        let hash = SHA256.hash(data: Data(base.utf8)).map { String(format: "%02x", $0) }.joined()
        return URL.cachesDirectory.appending(path: "manifest-\(hash).json")
    }

    func add(_ input: String) async throws {
        let base = try AddonClient.baseURL(from: input)
        let (manifest, data) = try await AddonClient.manifest(base: base)
        try? data.write(to: Self.cacheFile(base))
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
        try? FileManager.default.removeItem(at: Self.cacheFile(base))
        save()
    }

    func reload() async {
        isLoading = true
        defer { isLoading = false }
        NSLog("fuze: reload urls=%d", urls.count)
        defer { NSLog("fuze: reload end addons=%d failures=%d cancelled=%d", addons.count, failures.count, Task.isCancelled ? 1 : 0) }
        await withTaskGroup(of: (String, Result<(Manifest, Data), Error>).self) { group in
            for base in urls {
                group.addTask {
                    do { return (base, .success(try await AddonClient.manifest(base: base))) }
                    catch { return (base, .failure(error)) }
                }
            }
            // Výsledky se zapisují průběžně, pomalý addon nezdržuje ostatní.
            for await (base, result) in group where urls.contains(base) {
                switch result {
                case .success(let (manifest, data)):
                    try? data.write(to: Self.cacheFile(base))
                    addons.removeAll { $0.base == base }
                    addons.append(Addon(base: base, manifest: manifest))
                    failures[base] = nil
                    sort()
                case .failure(let error):
                    NSLog("fuze: manifest error %@", String(describing: error))
                    failures[base] = error.localizedDescription
                }
            }
        }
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
