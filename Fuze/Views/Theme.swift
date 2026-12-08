import SwiftUI

extension Color {
    static let fuzeBackground = Color(white: 0.13)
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
}

struct SectionHeader: View {
    let title: String
    var subtitle: String?
    var route: CatalogRoute?

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title3.bold()).lineLimit(1)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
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

/// Tmavé pozadí s rozmazanými barvami obrázku.
struct AmbientBackground: View {
    let url: URL?
    /// Jak moc barvy obrázku prosvítají (0–1).
    var strength: Double = 0.28
    var base: Color = .fuzeBackground

    var body: some View {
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

    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(wide ? .headline : .title3.bold()).lineLimit(1)
            Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.semibold))
            if wide { Spacer(minLength: 0) }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, wide ? 9 : 8)
        .frame(maxWidth: wide ? .infinity : nil, alignment: .leading)
        .background(.white.opacity(0.1), in: .capsule)
        .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1))
        .contentShape(.capsule)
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

/// Pozadí modálních oken: Liquid Glass (lom světla místo matného rozmazání),
/// přes něj průsvitné barvy z banneru a světlý okraj.
struct GlassSheetBackground: View {
    let url: URL?

    var body: some View {
        ZStack {
            Color.clear.glassEffect(.regular, in: .rect)
            AmbientBackground(url: url, strength: 0.15, base: .clear)
            // Lesk skla: světlejší horní okraj, který k dolu mizí.
            LinearGradient(colors: [.white.opacity(0.1), .clear],
                           startPoint: .top, endPoint: .center)
        }
        .overlay {
            ContainerRelativeShape().strokeBorder(
                LinearGradient(colors: [.white.opacity(0.42), .white.opacity(0.1)], startPoint: .top, endPoint: .bottom),
                lineWidth: 1)
        }
        .ignoresSafeArea()
    }
}

/// Skleněné okno vysouvané zespodu: přes celý displej (pod sklem prosvítá obsah
/// bez ztmavení jako v editoru widgetů), ale s mezerou nahoře, zaoblenými rohy
/// a zavřením stažením dolů jako klasické okno.
struct GlassCover<Content: View>: View {
    let url: URL?
    @ViewBuilder let content: () -> Content
    @Environment(\.dismiss) private var dismiss
    @State private var drag: CGFloat = 0
    /// Horní bezpečný okraj: pozadí prezentace ho ignoruje, okno má začínat pod stavovým řádkem.
    @State private var safeTop: CGFloat = 0
    private let gap: CGFloat = 0
    private let shape = RoundedRectangle(cornerRadius: 38, style: .continuous)

    var body: some View {
        ZStack(alignment: .top) {
            content()
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 38, topTrailingRadius: 38, style: .continuous))
                .padding(.top, gap)
            Capsule()
                .fill(.white.opacity(0.4))
                .frame(width: 36, height: 5)
                .padding(.top, gap + 6)
                .allowsHitTesting(false)
        }
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { safeTop = proxy.safeAreaInsets.top }
                    .onChange(of: proxy.safeAreaInsets.top) { _, top in safeTop = top }
            }
            .ignoresSafeArea()
        }
        .offset(y: drag)
        // Sklo jako pozadí prezentace (stejně jako editor widgetů), tvarované do okna.
        .presentationBackground {
            GlassSheetBackground(url: url)
                // Matnější než ostatní okna: navíc jemné mléčné sklo.
                .overlay { Rectangle().fill(.ultraThinMaterial).opacity(0.75) }
                .overlay { Color(white: 0.12).opacity(0.18) }
                .containerShape(shape)
                .clipShape(shape)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.top, safeTop + gap)
                .ignoresSafeArea()
                .offset(y: drag)
        }
        // Stažení dolů za horní část okna (záhlaví), obsah se dál normálně posouvá.
        .simultaneousGesture(
            DragGesture(minimumDistance: 12)
                .onChanged { value in
                    guard value.startLocation.y < 90 else { return }
                    drag = max(0, value.translation.height)
                }
                .onEnded { value in
                    guard value.startLocation.y < 90 else { return }
                    if value.translation.height > 120 || value.predictedEndTranslation.height > 320 {
                        dismiss()
                    } else {
                        withAnimation(.spring(duration: 0.3)) { drag = 0 }
                    }
                }
        )
    }
}

extension View {
    /// Skleněné okno zespodu (viz GlassCover).
    func glassCover<Content: View>(isPresented: Binding<Bool>, url: URL?,
                                   @ViewBuilder content: @escaping () -> Content) -> some View {
        fullScreenCover(isPresented: isPresented) {
            GlassCover(url: url, content: content)
        }
    }

    func glassCover<Item: Identifiable, Content: View>(item: Binding<Item?>, url: URL?,
                                                       @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        fullScreenCover(item: item) { value in
            GlassCover(url: url) { content(value) }
        }
    }
}
