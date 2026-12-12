import SwiftUI

struct StreamsView: View {
    @Environment(AddonStore.self) private var store
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    let context: PlaybackContext
    /// Ve skleněném modálním okně (z detailu) místo vložení do navigace.
    var modal = false

    private var type: String { context.item.type }
    private var videoID: String { context.videoID }

    private struct Source: Identifiable {
        let id = UUID()
        let addonName: String
        let addonBase: String
        /// Skupina v přepínači: služba (Webshare…) nebo doplněk.
        let group: String
        let order: Int
        let stream: StreamItem
    }

    @State private var sources: [Source] = []
    @State private var failed: [String] = []
    @State private var loaded = false
    @State private var playing: Playback?
    @State private var resolveError: String?
    /// Vybraná skupina v přepínači; nil = vše.
    @State private var selectedGroup: String?
    /// Torrenty, které TorBox má v mezipaměti (hrají hned).
    @State private var cachedTorrents: Set<String> = []
    @State private var selectedSource: Source.ID?
    @State private var menuSource: Source.ID?
    private let torbox = TorrentEngine.source == .torbox
    private let torrents = TorrentEngine.canPlay

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                // Po skupinách (služba / doplněk): nadpis, pod ním karty zdrojů.
                ForEach(shownGroups, id: \.self) { group in
                    if selectedGroup == nil && groups.count > 1 {
                        Text(group)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.top, 10)
                    }
                    ForEach(sources.filter { $0.group == group }) { source in
                        // Klepnutí kartu vybere (zvýrazní), přehrává se tlačítkem ▶.
                        StreamCard(stream: source.stream,
                                   cached: torbox ? source.stream.infoHash.map { cachedTorrents.contains($0.lowercased()) } : nil,
                                   torrent: source.stream.infoHash != nil,
                                   selected: selectedSource == source.id) { showPlayers(source) }
                            .onTapGesture {
                                withAnimation(.snappy(duration: 0.2)) {
                                    selectedSource = selectedSource == source.id ? nil : source.id
                                }
                            }
                            .contextMenu { externalPlayers(source.stream) }
                            // ▶ zvýrazní kartu a nabídne přehrávače (jako podržení).
                            .confirmationDialog(source.stream.name?.split(separator: "\n").first.map(String.init) ?? "Přehrát",
                                                isPresented: Binding(get: { menuSource == source.id },
                                                                     set: { if !$0 { menuSource = nil; selectedSource = nil } }),
                                                titleVisibility: .hidden) {
                                if let raw = source.stream.url {
                                    ForEach(PlaybackPreferences.Player.available) { player in
                                        Button(player.name) { play(raw, in: player) }
                                    }
                                    Button("Kopírovat odkaz") { copyLink(raw) }
                                }
                                Button("Zrušit", role: .cancel) {}
                            }
                    }
                }
                ForEach(failed, id: \.self) {
                    Label($0, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
                }
                if !loaded {
                    ForEach(0..<4, id: \.self) { _ in StreamCard.placeholder }
                }
            }
            .padding(.horizontal)
            .padding(.top, groups.count > 1 ? 4 : 0)
            .padding(.bottom, 24)
        }
        // Přepínač služeb nahoře (jako „Apple Music / Knihovna“ v Hudbě).
        .safeAreaInset(edge: .top, spacing: 0) {
            if groups.count > 1 {
                SegmentedCapsule(options: [nil] + groups.map(Optional.some),
                                 title: { $0 ?? "Vše" },
                                 selection: $selectedGroup)
                    .padding(.horizontal)
                    .padding(.bottom, 8)
            }
        }
        .containerBackground(.clear, for: .navigation)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if modal {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Zavřít", systemImage: "xmark") { dismiss() }
                }
            }
        }
        .overlay {
            if loaded && sources.isEmpty && failed.isEmpty {
                ContentUnavailableView("Žádné zdroje", systemImage: "film.stack")
            }
        }
        .navigationTitle(context.title)
        .task { await load() }
        .playerPresentation(item: $playing)
        .alert("Nelze přehrát", isPresented: Binding(get: { resolveError != nil }, set: { if !$0 { resolveError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(resolveError ?? "")
        }
    }

    private func open(_ source: Source) {
        // Výchozí přehrávač z Nastavení → Přehrávač.
        if let raw = source.stream.url, !PlaybackPreferences.defaultPlayer.isInternal {
            openExternal(raw, in: PlaybackPreferences.defaultPlayer)
        } else if source.stream.url != nil || source.stream.infoHash != nil {
            // Torrent: odkaz vydá TorBox až v přehrávači.
            playing = Playback(stream: source.stream, addonBase: source.addonBase, context: context)
            if PlaybackPreferences.defaultPlayer == .vlcKit { playing?.engine = .vlc }
            if PlaybackPreferences.defaultPlayer == .aether { playing?.engine = .aether }
        } else if let url = source.stream.externalUrl.flatMap(URL.init(string:)) {
            openURL(url)
        }
    }

    /// Nabídka po podržení zdroje (jako ve Fusion): přehrávače z Nastavení → Přehrávač a kopírování odkazu.
    @ViewBuilder
    private func externalPlayers(_ stream: StreamItem) -> some View {
        if let raw = stream.url {
            ForEach(PlaybackPreferences.Player.available) { player in
                Button {
                    play(raw, in: player)
                } label: {
                    Label(player.name, systemImage: player.isInternal ? "play.circle" : "arrow.up.forward.app")
                }
            }
            Divider()
            Button {
                copyLink(raw)
            } label: {
                Label("Kopírovat odkaz", systemImage: "doc.on.doc")
            }
        }
    }

    /// ▶: u přímého odkazu nabídka přehrávačů, jinak (torrent, odkaz ven) rovnou otevřít.
    private func showPlayers(_ source: Source) {
        guard source.stream.url != nil else { return open(source) }
        withAnimation(.snappy(duration: 0.2)) { selectedSource = source.id }
        menuSource = source.id
    }

    private func play(_ raw: String, in player: PlaybackPreferences.Player) {
        guard player.isInternal else { return openExternal(raw, in: player) }
        guard let source = sources.first(where: { $0.stream.url == raw }) else { return }
        playing = Playback(stream: source.stream, addonBase: source.addonBase, context: context)
        switch player {
        case .vlcKit: playing?.engine = .vlc
        case .aether: playing?.engine = .aether
        default: break
        }
    }

    /// Kopíruje odkaz vyžádaný z telefonu (Webshare je vázaný na IP adresu).
    private func copyLink(_ raw: String) {
        Task {
            var link = raw
            if let url = URL(string: raw), let resolved = try? await StreamResolver.resolve(url) {
                link = resolved.absoluteString
            }
            UIPasteboard.general.string = link
        }
    }

    /// Do jiné aplikace jde už odkaz vyžádaný z telefonu (Webshare je vázaný na IP adresu).
    private func openExternal(_ raw: String, in player: PlaybackPreferences.Player) {
        Task {
            var link = raw
            if let url = URL(string: raw) {
                do { link = try await StreamResolver.resolve(url).absoluteString } catch {
                    resolveError = error.localizedDescription
                    return
                }
            }
            if let external = player.url(for: link) { openURL(external) }
        }
    }

    /// Skupiny v pořadí, jak přišly jejich zdroje.
    private var groups: [String] {
        var seen = Set<String>()
        return sources.map(\.group).filter { seen.insert($0).inserted }
    }

    private var shownGroups: [String] {
        guard let selectedGroup, groups.contains(selectedGroup) else { return groups }
        return [selectedGroup]
    }

    private func load() async {
        guard !loaded else { return }
        sources = []
        failed = []
        // Doplňky na IMDb id (Torrentio…) dostanou u titulů Stream Cinema (scc:…) id tt…[:řada:díl].
        let imdbID = TMDBClient.imdbID(in: context.item.id).map { imdb in
            context.season.map { "\(imdb):\($0):\(context.episode ?? 1)" } ?? imdb
        }
        let providers: [(Addon, String)] = store.addons.compactMap { addon in
            if addon.manifest.handles("stream", type: type, id: videoID) { return (addon, videoID) }
            if let imdbID, imdbID != videoID, addon.manifest.handles("stream", type: type, id: imdbID) { return (addon, imdbID) }
            return nil
        }
        await withTaskGroup(of: (Int, Addon, Result<[StreamItem], Error>).self) { group in
            for (order, (addon, videoID)) in providers.enumerated() {
                let type = type
                group.addTask {
                    do {
                        let streams = try await AddonClient.streams(base: addon.base, type: type, id: videoID)
                        return (order, addon, .success(streams))
                    } catch {
                        return (order, addon, .failure(error))
                    }
                }
            }
            for await (order, addon, result) in group {
                switch result {
                case .success(let streams):
                    // Torrenty (jen infoHash): TorBox nebo vestavěný klient (Nastavení → Torrenty).
                    sources += streams.filter { $0.url != nil || $0.externalUrl != nil || ($0.infoHash != nil && torrents) }
                        .map { Source(addonName: addon.manifest.name, addonBase: addon.base,
                                      group: $0.serviceName ?? addon.manifest.name, order: order, stream: $0) }
                    // Stabilní řazení zachová pořadí addonů i pořadí uvnitř addonu.
                    sources.sort { $0.order < $1.order }
                case .failure(let error):
                    failed.append("\(addon.manifest.name): \(error.localizedDescription)")
                }
            }
        }
        if !Task.isCancelled { loaded = true }
        if torbox {
            let hashes = sources.compactMap(\.stream.infoHash)
            if !hashes.isEmpty { cachedTorrents = await TorBox.cached(hashes) }
        }
    }
}


/// Karta zdroje ve stylu aplikace: odznak kvality vlevo, název a popis, štítky (HDR, Atmos…),
/// vpravo tlačítko přehrát.
private struct StreamCard: View {
    let stream: StreamItem
    /// Jen u torrentů: má ho TorBox v mezipaměti?
    var cached: Bool? = nil
    /// Torrent (přehraje vestavěný klient nebo TorBox).
    var torrent = false
    var selected = false
    var play: () -> Void = {}

    private var text: String { [stream.name, stream.title, stream.description].compactMap { $0 }.joined(separator: " ") }

    /// 4K / 1080p / 720p… z názvu nebo popisu.
    private var quality: String? {
        let lower = text.lowercased()
        if lower.contains("2160") || lower.range(of: #"\b4k\b"#, options: .regularExpression) != nil { return "4K" }
        for value in ["1440p", "1080p", "720p", "576p", "480p"] where lower.contains(value) { return value }
        return nil
    }

    private var badges: [String] {
        let lower = text.lowercased()
        var list: [String] = []
        if lower.contains("dolby vision") || lower.range(of: #"\bdv\b"#, options: .regularExpression) != nil { list.append("DV") }
        if lower.contains("hdr10+") { list.append("HDR10+") } else if lower.contains("hdr") { list.append("HDR") }
        if lower.contains("atmos") { list.append("Atmos") }
        if lower.contains("hevc") || lower.contains("x265") || lower.contains("h.265") { list.append("HEVC") }
        return list
    }

    /// První řádek názvu (scc-api posílá do názvu víc řádků).
    private var title: String {
        let lines = (stream.name ?? "").split(separator: "\n").map(String.init)
        return lines.first ?? stream.title ?? "Zdroj"
    }

    private var details: [String] {
        let extra = (stream.name ?? "").split(separator: "\n").dropFirst().map(String.init)
        let body = (stream.description ?? stream.title ?? "").split(separator: "\n").map(String.init)
        return (extra + body).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(quality ?? "SD")
                .font(.system(size: 13, weight: .heavy, design: .rounded))
                .frame(width: 52, height: 34)
                .background(.white.opacity(quality == "4K" ? 0.22 : 0.12), in: .rect(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(.white.opacity(0.15)))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).lineLimit(2)
                ForEach(Array(details.prefix(6).enumerated()), id: \.offset) { _, line in
                    Text(line).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
                if torrent, cached == nil {
                    Label("Torrent · stahuje se v telefonu", systemImage: "arrow.down.circle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                }
                if let cached {
                    Label(cached ? "TorBox · hraje hned" : "TorBox · nejdřív se stáhne",
                          systemImage: cached ? "bolt.fill" : "arrow.down.circle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(cached ? .yellow : .secondary)
                        .padding(.top, 2)
                }
                if !badges.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(badges, id: \.self) { badge in
                            Text(badge)
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(.white.opacity(0.1), in: .capsule)
                                .overlay(Capsule().stroke(.white.opacity(0.15)))
                        }
                    }
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 4)
            Button(action: play) {
                Image(systemName: stream.url != nil || stream.infoHash != nil ? "play.fill" : "arrow.up.right")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(selected ? .black : .white)
                    .frame(width: 40, height: 40)
                    .background(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.white.opacity(0.14)), in: .circle)
                    .overlay(Circle().stroke(.white.opacity(0.35)))
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Přehrát")
            .padding(.top, 2)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(selected ? 0.16 : 0.06), in: .rect(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(selected ? 0.7 : 0.22), lineWidth: selected ? 1.5 : 1))
        .contentShape(.rect(cornerRadius: 20))
    }

    /// Zástupce během načítání.
    static var placeholder: some View {
        HStack(alignment: .top, spacing: 12) {
            RoundedRectangle(cornerRadius: 9).fill(.white.opacity(0.1)).frame(width: 52, height: 34)
            VStack(alignment: .leading, spacing: 8) {
                SkeletonLine(width: 180, height: 14)
                SkeletonLine(width: 240, height: 10)
                SkeletonLine(width: 140, height: 10)
            }
            Spacer()
        }
        .padding(14)
        .background(.white.opacity(0.06), in: .rect(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(0.08)))
    }
}


/// Segmentový přepínač ve tvaru kapsle (jako „Apple Music / Knihovna“ v Hudbě):
/// skleněný podklad, vybraná položka v tmavší kapsli, která mezi položkami plyne.
struct SegmentedCapsule<Value: Hashable>: View {
    let options: [Value]
    let title: (Value) -> String
    @Binding var selection: Value
    @Namespace private var namespace

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.self) { option in
                let selected = option == selection
                Button {
                    withAnimation(.smooth(duration: 0.3)) { selection = option }
                } label: {
                    Text(title(option))
                        .font(.subheadline.weight(selected ? .semibold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(.white.opacity(selected ? 1 : 0.85))
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background {
                            if selected {
                                Capsule()
                                    .fill(.black.opacity(0.45))
                                    .matchedGeometryEffect(id: "selection", in: namespace)
                            }
                        }
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(4)
        .glassEffect(.regular, in: .capsule)
        .overlay(Capsule().stroke(.white.opacity(0.18)))
    }
}
