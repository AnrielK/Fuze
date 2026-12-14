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
    private let torbox = TorrentEngine.source == .torbox
    private let torrents = TorrentEngine.canPlay

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                // Po skupinách (služba / doplněk): nadpis, pod ním karty zdrojů.
                ForEach(shownGroups, id: \.self) { group in
                    if selectedGroup == nil && groups.count > 1 {
                        Text(group)
                            .fuzeGroupLabel()
                            .padding(.horizontal, 10)
                            .padding(.top, 18)
                            .padding(.bottom, 2)
                    }
                    ForEach(sources.filter { $0.group == group }) { source in
                        sourceRow(source)
                    }
                }
                ForEach(failed, id: \.self) {
                    Label($0, systemImage: "exclamationmark.triangle")
                        .font(.fuzeMeta).foregroundStyle(.secondary).padding(.horizontal, 6)
                }
                if !loaded {
                    ForEach(0..<4, id: \.self) { _ in StreamRowPlaceholder() }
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

    private func select(_ id: Source.ID) {
        withAnimation(.snappy(duration: 0.2)) { selectedSource = id }
    }

    private func sourceRow(_ source: Source) -> some View {
        // Klepnutí kartu vybere (zvýrazní), přehrává se tlačítkem ▶.
        let hash: String? = source.stream.infoHash?.lowercased()
        let cached: Bool? = torbox ? hash.map { cachedTorrents.contains($0) } : nil
        var notes: [(text: String, color: Color)] = []
        if source.stream.infoHash != nil, cached == nil { notes.append(("Torrent · stahuje se v telefonu", .secondary)) }
        if let cached { notes.append((cached ? "TorBox · hraje hned" : "TorBox · nejdřív se stáhne", cached ? .yellow : .secondary)) }
        let playable = source.stream.url != nil || source.stream.infoHash != nil
        return StreamRow(info: StreamRowInfo(source.stream), selected: selectedSource == source.id, notes: notes) {
                // ▶ označí stream a pustí ho přehrávačem z Nastavení.
                Button {
                    select(source.id)
                    open(source)
                } label: {
                    StreamPlayIcon(symbol: playable ? "play.fill" : "arrow.up.right", selected: selectedSource == source.id)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Přehrát")
            }
            .onTapGesture {
                withAnimation(.snappy(duration: 0.2)) {
                    selectedSource = source.id
                }
            }
            // Podržení označí stream a otevře nabídku přehrávačů.
            .contextMenu {
                externalPlayers(source.stream)
                    .onAppear { select(source.id) }
            }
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


/// Odznak kvality jako v iOS-SCC: jedna ikona pro rozlišení i HDR/DV (složka Quality v aplikaci).
struct QualityBadge: View {
    let resolution: String?
    let hdr: String?
    var size: CGFloat = 52

    private static var cache: [String: UIImage] = [:]

    static func image(_ name: String) -> UIImage? {
        if let cached = cache[name] { return cached }
        guard let path = Bundle.main.path(forResource: name, ofType: "png", inDirectory: "Quality"),
              let image = UIImage(contentsOfFile: path) else { return nil }
        cache[name] = image
        return image
    }

    /// Stupeň podle názvů ikon: UHD8K, UHD, QHD, FHD, HD, SD480…
    static func tier(_ raw: String?) -> String? {
        guard let value = raw?.uppercased(), !value.isEmpty else { return nil }
        if value.contains("4320") || value.contains("8K") { return "UHD8K" }
        if value.contains("2160") || value.contains("4K") || value.contains("UHD") { return "UHD" }
        if value.contains("1440") || value.contains("2K") || value.contains("QHD") { return "QHD" }
        if value.contains("1080") || value.contains("FHD") { return "FHD" }
        if value.contains("720") || value == "HD" { return "HD" }
        if value.contains("576") || value.contains("480") || value == "SD" { return "SD480" }
        if value.contains("360") { return "SD360" }
        if value.contains("240") { return "SD240" }
        if value.contains("144") { return "SD144" }
        return nil
    }

    /// DV se skoro vždy vysílá s HDR10 vrstvou, proto „DV-HDR“ (jako v iOS-SCC).
    static func suffix(_ raw: String?) -> String? {
        let value = (raw ?? "").uppercased()
        if value.contains("3D") { return "3D" }
        if value.contains("DOLBY") || value.contains("DOVI") || value.contains("DV") { return "DV-HDR" }
        if value.contains("HDR") || value.contains("HLG") || value.contains("PQ") || value.contains("2020") { return "HDR" }
        return nil
    }

    static func assetName(resolution: String?, hdr: String?) -> String? {
        guard let tier = tier(resolution) else { return nil }
        guard !tier.hasPrefix("SD"), let suffix = suffix(hdr) else { return tier }
        return "\(tier)-\(suffix)"
    }

    var body: some View {
        if let name = Self.assetName(resolution: resolution, hdr: hdr), let image = Self.image(name) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .accessibilityLabel([resolution, hdr].compactMap { $0 }.joined(separator: ", "))
        } else {
            // Neznámé rozlišení: textový záskok místo prázdného místa.
            Text(resolution ?? "–")
                .font(.fuzeBadge)
                .foregroundStyle(.secondary)
                .frame(width: size * 0.84, height: size * 0.56)
                .background(.white.opacity(0.1), in: .rect(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(.white.opacity(0.15)))
                .frame(width: size, height: size)
        }
    }
}

/// Údaje jednoho řádku streamu: služba, velikost · délka · kodek, jazyky zvuku a titulků.
struct StreamRowInfo {
    var title: String
    var verified = false
    var resolution: String?
    var hdr: String?
    var meta: [String] = []
    var audio: [String] = []
    var audioFormat: String?
    var subtitles: [String] = []
    /// Další řádky (název souboru, popis z cizího doplňku).
    var extra: [String] = []
    var titleLines = 1

    static let languageOrder = ["CZ", "SK", "EN"]

    static func sortLanguages(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }.sorted {
            (languageOrder.firstIndex(of: $0) ?? 99) < (languageOrder.firstIndex(of: $1) ?? 99)
        }
    }

    /// Stream z doplňku. Stream Cinema posílá „4K\n〈Webshare〉“ a řádky ▣ ♫ ◈ ⚑; jiné doplňky
    /// jen text, z něj se vezme kvalita a zbytek zůstane jako popis.
    init(_ stream: StreamItem) {
        let nameLines = (stream.name ?? "").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let body = (stream.description ?? stream.title ?? "").split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let all = ([stream.name, stream.title, stream.description].compactMap { $0 }).joined(separator: " ")
        let lower = all.lowercased()

        if let service = stream.serviceName, (stream.name ?? "").contains("〈") || stream.behaviorHints?.provider != nil {
            title = service
            verified = true
            resolution = nameLines.first { !$0.contains("〈") }
            var size: String?, duration: String?, codec: String?
            for line in body {
                if line.hasPrefix("▣") {
                    let parts = line.dropFirst().components(separatedBy: "◆").map { $0.trimmingCharacters(in: .whitespaces) }
                    codec = parts.first.flatMap { $0.isEmpty ? nil : $0 }
                    if parts.count > 1, parts[1] != "SDR" { hdr = parts[1] }
                } else if line.hasPrefix("♫") {
                    // Při přehrávání jen jazyky, bez kodeku a kanálů.
                } else if line.hasPrefix("◈") {
                    let parts = line.dropFirst().components(separatedBy: "·").map { $0.trimmingCharacters(in: .whitespaces) }
                    size = parts.first
                    duration = parts.count > 1 ? parts[1] : nil
                } else if line.hasPrefix("⚑") {
                    var text = String(line.dropFirst())
                    if let open = text.range(of: "SUB("), let close = text[open.upperBound...].firstIndex(of: ")") {
                        subtitles = text[open.upperBound..<close].components(separatedBy: "•")
                            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                        text.removeSubrange(open.lowerBound...close)
                    }
                    audio = text.components(separatedBy: CharacterSet(charactersIn: "•·"))
                        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                } else {
                    extra.append(line)
                }
            }
            meta = [size, duration, codec].compactMap { $0 }.filter { !$0.isEmpty }
        } else {
            title = nameLines.first ?? stream.title ?? "Zdroj"
            titleLines = 2
            if lower.contains("2160") || lower.range(of: #"\b4k\b"#, options: .regularExpression) != nil { resolution = "4K" }
            else { resolution = ["1440p", "1080p", "720p", "576p", "480p"].first { lower.contains($0) } }
            if lower.contains("dolby vision") || lower.range(of: #"\bdv\b"#, options: .regularExpression) != nil { hdr = "DV" }
            else if lower.contains("hdr") { hdr = "HDR" }
            extra = Array((nameLines.dropFirst() + body).prefix(6))
        }
    }

    /// Uložený nebo analyzovaný stream ze Správy databáze.
    init(_ info: SCCStreamInfo, verified: Bool = false) {
        let provider = info.provider.map { ["webshare": "Webshare", "fastshare": "Fastshare", "hellspy": "Hellspy"][$0] ?? $0.capitalized }
        title = provider ?? info.name
        self.verified = verified
        if let provider, !provider.isEmpty { extra = [info.name] } else { titleLines = 2 }
        let height = max(info.height ?? 0, (info.width ?? 0) * 9 / 16)
        resolution = height >= 4000 ? "8K" : height >= 1600 ? "4K" : height >= 1300 ? "1440p" : height >= 1000 ? "1080p"
            : height >= 700 ? "720p" : height > 0 ? "480p" : nil
        hdr = info.hdr
        var duration: String?
        if let seconds = info.duration, seconds > 60 {
            let minutes = Int((seconds / 60).rounded())
            duration = minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) min" : "\(minutes) min"
        }
        meta = [info.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }, duration,
                info.codec?.uppercased(), info.score.map { "skóre \($0)" }].compactMap { $0 }
        audio = Self.sortLanguages(info.audio.compactMap { Self.short($0.language) })
        subtitles = Self.sortLanguages(info.subtitles.compactMap { Self.short($0) })
        // Formát nejlepší české (jinak anglické, jinak jakékoli) stopy.
        let czech = info.audio.filter { Self.short($0.language) == "CZ" }
        let english = info.audio.filter { Self.short($0.language) == "EN" }
        let picked = !czech.isEmpty ? czech : !english.isEmpty ? english : info.audio
        let codec = picked.compactMap { Self.audioName($0.codec) }.first
        let channels = picked.compactMap { Int(($0.channels ?? "").prefix { $0.isNumber }) }.max() ?? 0
        let layout = channels >= 8 ? "7.1" : channels == 7 ? "6.1" : channels == 6 ? "5.1" : channels == 2 ? "2.0" : nil
        let format = [codec, layout].compactMap { $0 }.joined(separator: " ")
        audioFormat = format.isEmpty ? nil : format
    }

    /// Soubor z hledání (před analýzou): vše z názvu souboru.
    init(file result: SCCAccount.FileResult, saved: Bool) {
        title = result.name
        titleLines = 3
        let lower = result.name.lowercased()
        func has(_ pattern: String) -> Bool { lower.range(of: pattern, options: .regularExpression) != nil }
        if has(#"2160p|\b4k\b|uhd"#) { resolution = "4K" }
        else { resolution = ["1440p", "1080p", "720p", "576p", "480p"].first { lower.contains($0) } }
        if has(#"\bdv\b|dovi|dolby.?vision"#) { hdr = "DV" } else if lower.contains("hdr") { hdr = "HDR" }
        var parts: [String] = []
        if let size = result.size, size > 0 { parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
        if has(#"hevc|x265|h\.?265"#) { parts.append("HEVC") } else if has(#"x264|h\.?264|avc"#) { parts.append("H.264") }
        if let match = result.match { parts.append("shoda \(Int((match * 100).rounded())) %") }
        if result.votes.up + result.votes.down > 0 { parts.append("👍 \(result.votes.up)  👎 \(result.votes.down)") }
        meta = parts
        if has(#"cz.?tit|titulky"#) { subtitles = ["CZ"] }
        if has(#"cz.?dab|dabing|\bcz\b|\bcze\b"#) { audio = ["CZ"] }
        else if let language = result.language, audio.isEmpty, subtitles.isEmpty { audio = [language.uppercased()] }
        if lower.contains("atmos") { audioFormat = "Atmos" }
        if saved { extra = ["Už v databázi"] }
    }

    static func short(_ language: String?) -> String? {
        guard let code = language?.lowercased().prefix(3) else { return nil }
        switch code {
        case "cs", "cz", "cze", "ces": return "CZ"
        case "en", "eng": return "EN"
        case "sk", "slk", "slo": return "SK"
        default:
            switch code.prefix(2) {
            case "cs", "cz": return "CZ"
            case "en": return "EN"
            case "sk": return "SK"
            default: return nil
            }
        }
    }

    static func audioName(_ codec: String?) -> String? {
        guard let codec = codec?.uppercased(), !codec.isEmpty else { return nil }
        if codec.contains("TRUEHD") || codec.contains("MLP") { return "TrueHD" }
        if codec.contains("EAC3") || codec.contains("E-AC-3") { return "DD+" }
        if codec.contains("AC3") || codec.contains("AC-3") { return "DD" }
        if codec.contains("DTS") { return "DTS" }
        if codec.contains("AAC") { return "AAC" }
        if codec.contains("FLAC") { return "FLAC" }
        if codec.contains("OPUS") { return "Opus" }
        return codec
    }
}

/// Řádek streamu ve stylu seznamu dílů (aplikace TV): odznak kvality místo náhledu, údaje,
/// vpravo kulaté tlačítko, mezi řádky tenká čára. Vybraný řádek má jemné pozadí.
struct StreamRow<Trailing: View>: View {
    let info: StreamRowInfo
    var selected = false
    var dimmed = false
    var notes: [(text: String, color: Color)] = []
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            QualityBadge(resolution: info.resolution, hdr: info.hdr)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if info.verified {
                        Image(systemName: "checkmark.seal.fill")
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .green)
                            .font(.subheadline)
                    }
                    Text(info.title).font(.fuzeRowTitle).lineLimit(info.titleLines)
                }
                if !info.meta.isEmpty {
                    Text(info.meta.joined(separator: " · "))
                        .font(.fuzeSubtitle).foregroundStyle(.secondary).lineLimit(2)
                }
                if !info.audio.isEmpty || !info.subtitles.isEmpty || info.audioFormat != nil {
                    HStack(spacing: 14) {
                        if !info.audio.isEmpty || info.audioFormat != nil {
                            Label((info.audio + [info.audioFormat].compactMap { $0 }).joined(separator: " "),
                                  systemImage: "speaker.wave.2.fill")
                        }
                        if !info.subtitles.isEmpty {
                            Label(info.subtitles.joined(separator: " "), systemImage: "captions.bubble.fill")
                        }
                    }
                    .labelStyle(StreamRowLabel())
                    .font(.fuzeMeta).foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                ForEach(Array(info.extra.enumerated()), id: \.offset) { _, line in
                    Text(line).font(.fuzeMeta).foregroundStyle(.tertiary).lineLimit(2)
                }
                ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                    Text(note.text).font(.fuzeMeta.weight(.semibold)).foregroundStyle(note.color).lineLimit(3)
                }
            }
            Spacer(minLength: 4)
            trailing()
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? AnyShapeStyle(.white.opacity(0.1)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 18))
        // Vybraný řádek: tenký světlý rámeček.
        .overlay {
            RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(selected ? 0.28 : 0), lineWidth: 1)
        }
        .overlay(alignment: .bottom) {
            // Čára od textu doprava jako v seznamu dílů.
            Rectangle().fill(.white.opacity(selected ? 0 : 0.12)).frame(height: 0.5).padding(.leading, 76)
        }
        // Malá mezera kolem vybraného, ať se sousední vybrané neslévají.
        .padding(.vertical, selected ? 3 : 0)
        .animation(.snappy(duration: 0.2), value: selected)
        .opacity(dimmed ? 0.55 : 1)
        .contentShape(.rect(cornerRadius: 18))
    }
}

/// Ikona a text blíž u sebe než u výchozího Label.
private struct StreamRowLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon.imageScale(.small); configuration.title }
    }
}

/// Zástupce řádku streamu během načítání.
struct StreamRowPlaceholder: View {
    var body: some View {
        HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 10).fill(.white.opacity(0.1)).frame(width: 46, height: 38).frame(width: 52)
            VStack(alignment: .leading, spacing: 8) {
                SkeletonLine(width: 120, height: 14)
                SkeletonLine(width: 200, height: 10)
                SkeletonLine(width: 110, height: 10)
            }
            Spacer()
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 10)
        .overlay(alignment: .bottom) {
            Rectangle().fill(.white.opacity(0.12)).frame(height: 0.5).padding(.leading, 76)
        }
    }
}

/// Tlačítko přehrát v řádku streamu (bílé u vybraného).
private struct StreamPlayIcon: View {
    let symbol: String
    var selected = false
    var body: some View { SCCCircleIcon(symbol: symbol, selected: selected) }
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
