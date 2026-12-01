import SwiftUI
import Observation
import UniformTypeIdentifiers

enum WidgetStyle: String, Codable, CaseIterable, Identifiable {
    case hero, spotlight, cinematic, wide, classic, numbered, cards

    var id: String { rawValue }

    var name: String {
        switch self {
        case .hero: "Hlavní banner"
        case .spotlight: "Výběr"
        case .cinematic: "Filmový pás"
        case .wide: "Široké karty"
        case .classic: "Klasická řada"
        case .numbered: "Žebříček"
        case .cards: "Balíček karet"
        }
    }

    var summary: String {
        switch self {
        case .hero: "Velké obrázky přes celou šířku, hodí se na začátek."
        case .spotlight: "Jeden zvýrazněný titul a pod ním další."
        case .cinematic: "Široké karty s názvem, listuje se po jedné."
        case .wide: "Karty na šířku, vhodné pro rozkoukané."
        case .classic: "Plakáty s názvem a rokem."
        case .numbered: "Prvních deset s velkým pořadím."
        case .cards: "Překrývající se plakáty."
        }
    }
}

enum WidgetSource: Codable, Hashable {
    case catalog(addon: String, type: String, catalog: String)
    case watchlist
    case continueWatching
}

struct HomeWidget: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString
    var style: WidgetStyle
    var source: WidgetSource
    var title: String?
}

struct WidgetItem: Hashable {
    let preview: MetaPreview
    var context: PlaybackContext?
    var progress: Double?
    /// Vlastní popisek, např. název rozkoukaného dílu.
    var label: String?
}

@MainActor
@Observable
final class WidgetStore {
    private static let key = "homeWidgets"

    /// nil = uživatel nic neupravil a domovská obrazovka se skládá automaticky z addonů.
    private(set) var custom: [HomeWidget]? = UserDefaults.standard.data(forKey: WidgetStore.key)
        .flatMap { try? JSONDecoder().decode([HomeWidget].self, from: $0) }

    func widgets(_ addons: [Addon]) -> [HomeWidget] { custom ?? Self.starter(addons) }

    static func starter(_ addons: [Addon]) -> [HomeWidget] {
        let rows = HomeRow.all(addons)
        var list: [HomeWidget] = []
        if let first = rows.first {
            list.append(HomeWidget(id: "starter-hero", style: .hero, source: first.source))
        }
        list.append(HomeWidget(id: "starter-continue", style: .wide, source: .continueWatching))
        list.append(HomeWidget(id: "starter-watchlist", style: .classic, source: .watchlist))
        for (index, row) in rows.enumerated() {
            let style: WidgetStyle = switch index {
            case 1: .spotlight
            case 2: .numbered
            default: .classic
            }
            list.append(HomeWidget(id: "starter-\(row.id)", style: style, source: row.source))
        }
        return list
    }

    func title(_ widget: HomeWidget, addons: [Addon]) -> String {
        if let title = widget.title, !title.isEmpty { return title }
        return Self.sourceName(widget.source, addons: addons)
    }

    static func sourceName(_ source: WidgetSource, addons: [Addon]) -> String {
        switch source {
        case .watchlist: "Můj seznam"
        case .continueWatching: "Pokračovat ve sledování"
        case .catalog: HomeRow.find(source, in: addons)?.title ?? "Nedostupný katalog"
        }
    }

    func edit(_ addons: [Addon], _ change: (inout [HomeWidget]) -> Void) {
        var list = widgets(addons)
        change(&list)
        custom = list
        save()
    }

    func move(_ id: String, before target: String, addons: [Addon]) {
        edit(addons) { list in
            guard let from = list.firstIndex(where: { $0.id == id }) else { return }
            let moved = list.remove(at: from)
            let to = list.firstIndex(where: { $0.id == target }) ?? list.count
            list.insert(moved, at: to)
        }
    }

    func restoreStarter() {
        custom = nil
        UserDefaults.standard.removeObject(forKey: Self.key)
    }

    func exportData(_ addons: [Addon]) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(widgets(addons))) ?? Data()
    }

    func importData(_ data: Data) throws {
        custom = try JSONDecoder().decode([HomeWidget].self, from: data)
        save()
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(custom), forKey: Self.key)
    }
}

struct WidgetExport: Transferable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { $0.data }
            .suggestedFileName("Fuze-widgety.json")
    }
}

/// Seznam „Můj seznam“, ukládá se lokálně.
@MainActor
@Observable
final class WatchlistStore {
    private static let key = "watchlist"
    private(set) var items: [MetaPreview] = UserDefaults.standard.data(forKey: WatchlistStore.key)
        .flatMap { try? JSONDecoder().decode([MetaPreview].self, from: $0) } ?? []

    func contains(_ item: MetaPreview) -> Bool {
        items.contains { $0.id == item.id && $0.type == item.type }
    }

    func toggle(_ item: MetaPreview) {
        if contains(item) {
            items.removeAll { $0.id == item.id && $0.type == item.type }
        } else {
            items.insert(item, at: 0)
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(items), forKey: Self.key)
    }
}

/// Katalogy se sdílí mezi widgety, editorem a náhledy; obnoví se po 10 minutách nebo stažením dolů.
@MainActor
enum CatalogCache {
    private static var entries: [String: (date: Date, items: [MetaPreview])] = [:]
    private static var running: [String: Task<[MetaPreview], Error>] = [:]

    static func items(_ row: HomeRow) async throws -> [MetaPreview] {
        let key = "\(row.addon.base)|\(row.catalog.type)|\(row.catalog.id)"
        if let hit = entries[key], hit.date.timeIntervalSinceNow > -600 { return hit.items }
        if let task = running[key] { return try await task.value }
        let task = Task { try await AddonClient.catalog(base: row.addon.base, type: row.catalog.type, id: row.catalog.id) }
        running[key] = task
        defer { running[key] = nil }
        let items = try await task.value
        entries[key] = (.now, items)
        return items
    }

    static func clear() { entries = [:] }
}

/// Obrázky a údaje pro karty; každý titul se načte jen jednou.
@MainActor
enum ArtCache {
    private static var done: [String: Showcase] = [:]
    private static var running: [String: Task<Showcase, Never>] = [:]

    static func art(_ preview: MetaPreview, store: AddonStore, tmdb: TMDBClient?) async -> Showcase {
        let key = "\(preview.type)|\(preview.id)|\(tmdb == nil ? 0 : 1)"
        if let hit = done[key] { return hit }
        if let task = running[key] { return await task.value }
        let task = Task { await Showcase.load(preview, store: store, tmdb: tmdb) }
        running[key] = task
        let result = await task.value
        done[key] = result
        running[key] = nil
        return result
    }
}
