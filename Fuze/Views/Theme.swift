import SwiftUI

extension Color {
    /// Základ pozadí podle Nastavení → Vzhled (černé, jinak tmavě šedé).
    static var fuzeBackground: Color {
        AppBackground.current == .black ? .black : Color(white: 0.13)
    }
}

/// Jednotné písmo aplikace. Jen systémové textové styly: písmo iOS (SF) a velikost
/// podle Nastavení → Zobrazení a jas → Velikost textu (Dynamic Type), i tučné písmo.
extension Font {
    /// Nadpis sekce: Obsazení, Trailery, řady, widgety na domovské stránce.
    static let fuzeSection = Font.title3.bold()
    /// Název řádku v seznamu (nastavení, editory, výběry).
    static let fuzeRowTitle = Font.subheadline.weight(.semibold)
    /// Název na kartě: díl, stream, soubor.
    static let fuzeCardTitle = Font.footnote.weight(.semibold)
    /// Název pod plakátem.
    static let fuzePosterTitle = Font.caption.weight(.medium)
    /// Druhý řádek, popis.
    static let fuzeSubtitle = Font.footnote
    /// Drobné údaje: rok, délka, počet streamů.
    static let fuzeMeta = Font.caption2
    /// Popisek skupiny („VYBER ZDROJ OBSAHU“, služba u streamů).
    static let fuzeGroup = Font.caption.weight(.semibold)
    /// Odznak skóre/kvality na kartě.
    static let fuzeBadge = Font.system(.caption, design: .rounded, weight: .heavy)
}

extension View {
    /// Popisek skupiny: malé verzálky v šedé, všude stejně.
    func fuzeGroupLabel() -> some View {
        font(.fuzeGroup).foregroundStyle(.secondary).textCase(.uppercase)
    }
}

/// Jedna řada katalogu na domovské obrazovce.
struct HomeRow: Identifiable, Hashable {
    let addon: Addon
    let catalog: Manifest.Catalog

    /// Bez adresy addonu, ta může obsahovat token a ID se ukládá do nastavení.
    var id: String { "\(addon.manifest.id)|\(catalog.type)|\(catalog.id)" }
    var title: String { catalog.name ?? catalog.id }
    var source: WidgetSource { .catalog(addon: addon.manifest.id, type: catalog.type, catalog: catalog.id) }

    static func find(_ source: WidgetSource, in addons: [Addon]) -> HomeRow? {
        guard case let .catalog(addonID, type, catalogID) = source,
              let addon = addons.first(where: { $0.manifest.id == addonID }),
              let catalog = addon.manifest.catalogs.first(where: { $0.type == type && $0.id == catalogID })
        else { return nil }
        return HomeRow(addon: addon, catalog: catalog)
    }
    var typeName: String {
        switch catalog.type {
        case "movie": "Filmy"
        case "series": "Seriály"
        default: catalog.type
        }
    }
    var subtitle: String { "\(addon.manifest.name) · \(typeName)" }

    static func all(_ addons: [Addon]) -> [HomeRow] {
        var seen = Set<String>()
        return addons.flatMap { addon in
            addon.manifest.catalogs.filter { !$0.requiresInput }.map { HomeRow(addon: addon, catalog: $0) }
        }
        .filter { seen.insert($0.id).inserted }
    }
}

struct CatalogRoute: Hashable {
    let row: HomeRow
    let search: String?
    /// Tematický seznam Stream Cinema (filmy i seriály s tímto tagem).
    var tag: String? = nil

    var title: String { tag.map(ThematicCatalog.label) ?? row.title }
    /// Klíč pro uložené filtry a řazení mřížky.
    var storageKey: String { tag.map { "tag:\($0)" } ?? row.id }

    /// Celý tematický seznam v mřížce (přes doplněk Stream Cinema).
    @MainActor
    static func thematic(_ key: String, addons: [Addon]) -> CatalogRoute? {
        guard let addon = ThematicCatalog.addon(in: addons),
              let catalog = addon.manifest.catalogs.first(where: { $0.id == "scc-movies" }) ?? addon.manifest.catalogs.first
        else { return nil }
        return CatalogRoute(row: HomeRow(addon: addon, catalog: catalog), search: nil, tag: key)
    }
}

struct SectionHeader: View {
    let title: String
    var subtitle: String?
    var route: CatalogRoute?

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.fuzeSection).lineLimit(1)
                if let subtitle {
                    Text(subtitle).font(.fuzeMeta).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if let route {
                NavigationLink(value: route) { CircleIcon(symbol: "arrow.right") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Zobrazit vše")
            }
        }
        .padding(.horizontal)
    }
}

/// Barva pozadí podle právě zobrazeného obrázku (banner na domovské stránce).
@MainActor
@Observable
final class Ambient {
    var url: URL?
}

/// Pozadí aplikace (Nastavení → Vzhled).
enum AppBackground: String, CaseIterable, Identifiable {
    /// Tmavé s rozmazanými barvami právě zobrazeného obrázku.
    case ambient
    /// Jednolité tmavě šedé.
    case dark
    /// Černé (OLED).
    case black

    static let key = "appBackground"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .ambient: "Barevné podle obrázku"
        case .dark: "Tmavé"
        case .black: "Černé"
        }
    }

    static var current: AppBackground {
        AppBackground(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .ambient
    }
}

/// Tmavé pozadí s rozmazanými barvami obrázku (podle Nastavení → Vzhled i bez nich).
struct AmbientBackground: View {
    let url: URL?
    /// Jak moc barvy obrázku prosvítají (0–1).
    var strength: Double = 0.28
    /// nil = základ podle nastavení (tmavě šedé / černé).
    var base: Color? = nil
    @AppStorage(AppBackground.key) private var mode = AppBackground.ambient.rawValue

    private var style: AppBackground { AppBackground(rawValue: mode) ?? .ambient }

    var body: some View {
        let base = self.base ?? (style == .black ? Color.black : Color(white: 0.13))
        let url = style == .ambient ? self.url : nil
        ZStack {
            base
            Color.clear
                .overlay {
                    if let url {
                        CachedImage(url: url) { image in
                            image.resizable().scaledToFill()
                        } placeholder: {
                            Color.clear
                        }
                        .blur(radius: 100)
                        .saturation(0.9)
                        .opacity(strength)
                        .transition(.opacity)
                        .id(url)
                    }
                }
                .clipped()
            LinearGradient(stops: [.init(color: .clear, location: 0),
                                   .init(color: base.opacity(0.5), location: 0.5),
                                   .init(color: base.opacity(0.8), location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.8), value: url)
        .allowsHitTesting(false)
    }
}

/// Kapsle s tenkým rámečkem pro nabídky (Pokračovat ve sledování, výběr série).
struct PillLabel: View {
    let title: String
    /// Přes celou šířku jako nadpisy sekcí Trailery a Obsazení.
    var wide = false

    /// Nadpis s šipkami nahoru a dolů bez rámečku (jako výběr řady v aplikaci TV).
    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(.fuzeSection).lineLimit(1)
            Image(systemName: "chevron.up.chevron.down")
                .font(.fuzeCardTitle)
                .foregroundStyle(.secondary)
            if wide { Spacer(minLength: 0) }
        }
        .foregroundStyle(.white)
        .padding(.vertical, 4)
        .frame(maxWidth: wide ? .infinity : nil, alignment: .leading)
        .contentShape(.rect)
    }
}

/// Kulaté tlačítko s ikonou a tenkým rámečkem.
struct CircleIcon: View {
    let symbol: String
    var size: CGFloat = 30

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(.white.opacity(0.1), in: .circle)
            .overlay(Circle().strokeBorder(.white.opacity(0.18), lineWidth: 1))
            .contentShape(.circle)
    }
}

/// Pozadí modálních oken: rozmazané sklo, jemné barvy z banneru a světlý okraj.
struct GlassSheetBackground: View {
    let url: URL?
    @AppStorage(AppBackground.key) private var mode = AppBackground.ambient.rawValue

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            // Černé pozadí: okno skoro černé, jen s náznakem skla.
            if mode == AppBackground.black.rawValue { Color.black.opacity(0.85) }
            AmbientBackground(url: url, strength: 0.22, base: .clear)
            Color(white: 0.15).opacity(0.1)
            // Lesk skla: světlejší horní okraj, který k dolu mizí.
            LinearGradient(colors: [.white.opacity(0.12), .white.opacity(0.03), .clear],
                           startPoint: .top, endPoint: .center)
        }
        .overlay {
            ContainerRelativeShape().strokeBorder(
                LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.08)], startPoint: .top, endPoint: .bottom),
                lineWidth: 1)
        }
        .ignoresSafeArea()
    }
}
