import Foundation
import Observation
import CryptoKit
import OSLog

struct Addon: Identifiable, Hashable {
    let base: String
    let manifest: Manifest
    var id: String { base }
}

@MainActor
@Observable
final class AddonStore {
    private static let key = "addonURLs"
    private static let log = Logger(subsystem: "com.anrielk.fuze", category: "addons")

    private(set) var urls: [String] = AddonStore.loadURLs()
    /// Všechny nainstalované addony včetně vypnutých (pro nastavení).
    private(set) var installed: [Addon] = []
    /// Vypnuté addony se nikde nepoužívají, ale zůstávají nainstalované.
    private(set) var disabled = Set(UserDefaults.standard.stringArray(forKey: AddonStore.disabledKey) ?? [])
    private static let disabledKey = "disabledAddons"
    /// Zapnuté addony; používá je celá aplikace.
    var addons: [Addon] { installed.filter { !disabled.contains($0.base) } }

    func isEnabled(_ base: String) -> Bool { !disabled.contains(base) }

    func setEnabled(_ base: String, _ enabled: Bool) {
        if enabled { disabled.remove(base) } else { disabled.insert(base) }
        UserDefaults.standard.set(Array(disabled), forKey: Self.disabledKey)
    }
    private(set) var failures: [String: String] = [:]
    private(set) var isLoading = false

    /// Uložené manifesty zpřístupní addony hned po spuštění, i když server teprve startuje.
    init() {
        installed = urls.compactMap { base in
            guard let data = try? Data(contentsOf: Self.cacheFile(base)),
                  let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { return nil }
            return Addon(base: base, manifest: manifest)
        }
    }

    /// Uložený manifest addonu (bez sítě; nil = addon ještě nebyl načten).
    nonisolated static func cachedManifest(_ base: String) -> Manifest? {
        guard let data = try? Data(contentsOf: cacheFile(base)) else { return nil }
        return try? JSONDecoder().decode(Manifest.self, from: data)
    }

    private nonisolated static func cacheFile(_ base: String) -> URL {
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
        installed.removeAll { $0.base == base }
        installed.append(Addon(base: base, manifest: manifest))
        sort()
        failures[base] = nil
    }

    /// Znovu stáhne manifest jednoho addonu (nové katalogy, verze).
    func refresh(_ base: String) async {
        await load(base)
    }

    /// Nahradí addon novou adresou (jiné nastavení); zachová pořadí i zapnutí.
    /// Nová adresa se nejdřív ověří stažením manifestu, při chybě zůstane původní.
    @discardableResult
    func replace(_ old: String, with input: String) async throws -> String {
        let base = try AddonClient.baseURL(from: input)
        guard base != old else {
            await load(base)
            return base
        }
        let (manifest, data) = try await AddonClient.manifest(base: base)
        try? data.write(to: Self.cacheFile(base))
        let wasDisabled = disabled.contains(old)
        if let index = urls.firstIndex(of: old) {
            urls[index] = base
        } else if !urls.contains(base) {
            urls.append(base)
        }
        // Stejná adresa už mohla být nainstalovaná zvlášť: nechá se jen jednou.
        var seen = Set<String>()
        urls = urls.filter { seen.insert($0).inserted }
        save()
        installed.removeAll { $0.base == old || $0.base == base }
        installed.append(Addon(base: base, manifest: manifest))
        sort()
        disabled.remove(old)
        if wasDisabled { disabled.insert(base) }
        UserDefaults.standard.set(Array(disabled), forKey: Self.disabledKey)
        failures[old] = nil
        failures[base] = nil
        try? FileManager.default.removeItem(at: Self.cacheFile(old))
        return base
    }

    func remove(_ base: String) {
        urls.removeAll { $0 == base }
        installed.removeAll { $0.base == base }
        disabled.remove(base)
        UserDefaults.standard.set(Array(disabled), forKey: Self.disabledKey)
        failures[base] = nil
        try? FileManager.default.removeItem(at: Self.cacheFile(base))
        save()
    }

    func reload() async {
        isLoading = true
        defer { isLoading = false }
        // Každý addon se zapíše hned po stažení, pomalý nezdržuje ostatní.
        await withDiscardingTaskGroup { group in
            for base in urls {
                group.addTask { await self.load(base) }
            }
        }
        Self.log.notice("reload end addons=\(self.installed.count, privacy: .public) failures=\(self.failures.count, privacy: .public)")
    }

    private func load(_ base: String) async {
        do {
            let (manifest, data) = try await AddonClient.manifest(base: base)
            // Addon mohl být mezitím odebrán.
            guard urls.contains(base) else { return }
            try? data.write(to: Self.cacheFile(base))
            installed.removeAll { $0.base == base }
            installed.append(Addon(base: base, manifest: manifest))
            failures[base] = nil
            sort()
        } catch {
            guard urls.contains(base) else { return }
            failures[base] = error.localizedDescription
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
        let next = PlaybackContext(item: context.item, videoID: video.id, title: "\(meta.name) · \(video.label)",
                                   season: video.season, episode: video.episode ?? video.number)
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
        installed.sort { (urls.firstIndex(of: $0.base) ?? 0) < (urls.firstIndex(of: $1.base) ?? 0) }
    }

    /// UserDefaults slouží jen k převodu ze starší verze a jako záloha, kdyby Keychain selhal
    /// (může se stát u některých způsobů podepsání).
    static func loadURLs() -> [String] {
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
