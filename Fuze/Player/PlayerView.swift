import SwiftUI
import Translation

struct PlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AddonStore.self) private var addons
    @Environment(WatchStore.self) private var watch
    @Environment(TraktService.self) private var trakt
    @Environment(TMDBSettings.self) private var tmdb

    let playback: Playback
    let onNext: (Playback) -> Void

    private var context: PlaybackContext { playback.context }

    @State private var player = MPVPlayer()
    @State private var subtitles: [SubtitleItem] = []
    @State private var showControls = true
    @State private var interaction = 0
    @State private var scrub: Double?
    @State private var next: Playback?
    @State private var nextResolved = false
    @State private var appliedRemoteProgress = false
    @State private var translation: TranslationSession.Configuration?
    @State private var translated: [String: String] = [:]
    @State private var translationKey: String?
    /// Texty titulků ze souboru, který se překládá celý dopředu (jazykový model).
    @State private var pretranslationKeys: Set<String> = []
    /// Titulky vložené ve videu přečtené z mezipaměti dopředu a jejich překlady podle volného klíče.
    @State private var lookaheadCues: [SubtitleCue] = []
    @State private var lookaheadKeys: Set<String> = []
    @State private var looseTranslated: [String: String] = [:]
    /// Repliky, jejichž překlad selhal: zkusí se znovu až po tomto čase (zatím se ukazuje originál).
    @State private var retryAt: [String: Double] = [:]
    @State private var pretranslation: (done: Int, total: Int)?
    @State private var reportedTranslationError = false
    /// Postavy a jejich rod z TMDB (pro překlad jazykovým modelem).
    @State private var cast = CastGenders()
    private let showsOriginal = PlaybackPreferences.showOriginal
    /// Vlastní náhrady v překladu (Nastavení); použijí se při zobrazení, uložený překlad se nemění.
    private let glossary = Glossary.load()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VideoSurface(player: player).ignoresSafeArea()

            Color.clear
                .contentShape(.rect)
                .ignoresSafeArea()
                .onTapGesture {
                    showControls.toggle()
                    interaction += 1
                }

            if let error = player.error {
                ContentUnavailableView("Nelze přehrát", systemImage: "exclamationmark.triangle",
                                       description: Text(error))
                    .allowsHitTesting(false)
            } else if !player.isLoaded || player.isBuffering {
                ProgressView().controlSize(.large).allowsHitTesting(false)
            }

            if player.translating, let line = player.currentLine {
                TranslatedSubtitle(text: translated[line.text].map { glossary.apply($0) } ?? line.text, raised: visible,
                                   // Originál jen pod hotovým překladem (do té doby se ukazuje sám).
                                   original: showsOriginal && (translated[line.text].map { $0 != line.text } ?? false)
                                       ? line.text : nil)
                    .allowsHitTesting(false)
            }

            // Ovládání se jen zprůhlední, aby se při skrytí nezavřela otevřená nabídka.
            controls
                .opacity(visible ? 1 : 0)
                .allowsHitTesting(visible)

            if let next, showNextButton {
                Button("Další díl", systemImage: "forward.end.fill") { onNext(next) }
                    .buttonStyle(.glassProminent)
                    .padding(.trailing)
                    .padding(.bottom, 64)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
        .statusBarHidden(!visible)
        .persistentSystemOverlays(visible ? .automatic : .hidden)
        // Překlad titulků na zařízení (Apple Translation); jazyk titulků se pozná sám.
        .translationTask(translation) { session in
            await translateLoop { text, _ in try await session.translate(text).targetText }
        }
        // DeepL nebo jazykový model, řádek po řádku s předstihem.
        .task {
            guard player.translating, PlaybackPreferences.translateEngine != .onDevice,
                  let target = PlaybackPreferences.translateTarget else { return }
            let engine = PlaybackPreferences.translateEngine
            if let provider = engine.llm {
                await LLMTranslator.shared.reset(work: workTitle)
                // Jazykový model: po celých titulcích, s dalšími nepřeloženými v jedné dávce.
                await translateLoop(wholeCues: true) { text, context in
                    do {
                        return try await LLMTranslator.shared.translate(text, upcoming: upcomingLines(), provider: provider,
                                                                        target: target, characters: cast.characters)
                    } catch {
                        // Přetížený model nebo limit: replika se přeloží DeepL (je-li klíč), ať nezůstane v originále.
                        // Replika, která se právě překládá v dávce dopředu, není chyba.
                        if (error as? LLMTranslator.LLMError)?.isBusy != true { reportTranslationFailure(error) }
                        return try await OnlineTranslator.fallback(text, to: target, context: context)
                    }
                }
                return
            }
            await translateLoop { text, context in
                try await OnlineTranslator.translate(text, to: target, engine: engine, context: context)
            }
        }
        // Jazykový model přeloží celý soubor externích titulků dopředu, od aktuální pozice.
        // Znovu se spustí, až se načtou postavy z TMDB.
        .task(id: "\(pretranslationSource ?? "")|\(cast.isEmpty)") { await pretranslate() }
        // Vložené titulky (MKV) z mezipaměti přehrávače na minuty dopředu.
        .task(id: "\(lookaheadTrack ?? -1)|\(cast.isEmpty)") { await readAhead() }
        .task { await loadCast() }
        .task {
            if player.translating, let target = PlaybackPreferences.translateTarget {
                let engine = PlaybackPreferences.translateEngine
                let key = TranslationCache.key(video: context.key, engine: engine, target: target)
                translationKey = key
                translated.merge(TranslationCache.load(key)) { current, _ in current }
            }
            if player.translating, PlaybackPreferences.translateEngine == .onDevice,
               let target = PlaybackPreferences.translateTarget {
                translation = TranslationSession.Configuration(source: nil, target: Locale.Language(identifier: target))
            }
            player.load(url: playback.url, headers: playback.headers, start: watch.position(for: context))
            subtitles = playback.subtitles
            // Adresa vlastního souboru se addonům neposílá.
            guard context.item.type != WebDAVFile.type else { return }
            subtitles += await addons.subtitles(type: context.item.type, id: context.videoID)
        }
        .task(id: interaction) {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled && !player.isPaused && scrub == nil { showControls = false }
        }
        .onChange(of: Int(player.currentTime / 5)) { saveProgress() }
        // Rozkoukané na jiném zařízení (Trakt) se dohledá, až je známá délka.
        .onChange(of: player.duration) {
            guard !appliedRemoteProgress, player.duration > 0 else { return }
            appliedRemoteProgress = true
            if let fraction = watch.remoteProgress(for: context) { player.seek(to: player.duration * fraction) }
        }
        .onChange(of: player.isLoaded) { if player.isLoaded { scrobble(.start) } }
        .onChange(of: playing) {
            guard player.isLoaded, !player.hasEnded else { return }
            scrobble(playing ? .start : .pause)
        }
        // Další díl se hledá až ke konci, aby byl odkaz čerstvý.
        .task(id: fetchNext) {
            next = nil
            nextResolved = false
            guard fetchNext else { return }
            let found = await addons.nextPlayback(after: playback)
            if Task.isCancelled { return }
            next = found
            nextResolved = true
        }
        .onChange(of: player.hasEnded) {
            if player.hasEnded {
                watch.markWatched(context)
                trakt.scrobble(.stop, context, progress: 100)
            }
        }
        .onChange(of: player.hasEnded && nextResolved) { _, finished in
            guard finished else { return }
            if let next, PlaybackPreferences.autoplayNext { onNext(next) } else { dismiss() }
        }
        .onChange(of: scenePhase) {
            switch scenePhase {
            case .background:
                saveProgress()
                if let translationKey { TranslationCache.save(translationKey, translated) }
                // Během obrazu v obraze hraje druhý přehrávač, hlavní už stojí.
                guard !player.pip.isActive else { break }
                player.pause()
                player.setVideoEnabled(false)
            case .active:
                if !player.pip.isActive { player.setVideoEnabled(true) }
            default:
                break
            }
        }
        .onDisappear {
            if let translationKey { TranslationCache.save(translationKey, translated) }
            saveProgress()
            if player.isLoaded && !player.hasEnded {
                trakt.scrobble(.stop, context, progress: progress)
            }
            player.stop()
        }
    }

    private var visible: Bool { showControls || player.isPaused || player.error != nil }

    private var playing: Bool { !player.isPaused }

    private var progress: Double {
        player.duration > 0 ? player.currentTime / player.duration * 100 : 0
    }

    /// Překládá nadcházející řádky. Věta rozdělená do více titulků se přeloží vcelku
    /// a překlad se pak rozdělí zpátky na jednotlivé titulky; repliky dialogu, popisy zvuků
    /// a jména mluvčích se překládají zvlášť (`SubtitleText.plan`).
    /// Předchozí repliky se posílají jako kontext (DeepL, Google), aby překlad držel rod a tykání/vykání.
    /// Další ještě nepřeložené titulky, které přehrávač už zná (čtou se s předstihem).
    private func upcomingLines() -> [String] {
        let now = player.time
        return player.subtitleLines.filter { $0.start >= now - 1 && translated[$0.text] == nil }
            .sorted { $0.start < $1.start }.prefix(40).map(\.text)
    }

    /// - `wholeCues`: každý titulek zvlášť a celý (jazykový model si věty a dialogy pohlídá sám).
    private func translateLoop(wholeCues: Bool = false,
                               _ translate: (String, [String]) async throws -> String) async {
        var history: [String] = []
        var lastEnd = -Double.infinity
        while !Task.isCancelled {
            let now = player.time
            // Překlad titulku přečteného z mezipaměti s jiným formátováním.
            if !looseTranslated.isEmpty {
                for line in player.subtitleLines where translated[line.text] == nil {
                    if let known = looseTranslated[SubtitleText.looseKey(line.text)] { translated[line.text] = known }
                }
            }
            // Řádky ze souboru překládá předpřeklad; tady jen ty, které by jinak nestihl.
            guard let group = SubtitleGrouping.nextGroup(player.subtitleLines, time: now, isDone: { text in
                translated[text] != nil || (retryAt[text] ?? 0) > now
                    || (pretranslationKeys.contains(text) || lookaheadKeys.contains(text))
                    && (player.subtitleLines.first { $0.text == text }?.start ?? 0) - now > 3
            }) else {
                try? await Task.sleep(for: .milliseconds(60))
                continue
            }
            // Po delší pauze (střih, přeskok) začíná nová scéna a starý kontext by mátl.
            if group[0].start - lastEnd > 20 || group[0].start < lastEnd - 1 {
                history.removeAll()
            }
            let context = history
            var results: [String]?
            if wholeCues {
                results = []
                for cue in group {
                    guard let part = try? await translate(cue.text, context) else {
                        results = nil
                        break
                    }
                    results?.append(part)
                }
            } else {
                results = await SubtitleGrouping.translate(group) { text in try await translate(text, context) }
            }
            history = Array((history + group.map { SubtitleText.flatten($0.text) }).suffix(3))
            lastEnd = group.last?.end ?? lastEnd
            // Když překlad selže, ukazuje se zatím originál a za chvíli se zkusí znovu
            // (mezitím ho může doplnit překlad dopředu).
            guard let results else {
                for line in group { retryAt[line.text] = player.time + 3 }
                continue
            }
            for (line, part) in zip(group, results) where translated[line.text] == nil {
                translated[line.text] = part
            }
        }
    }

    /// Soubor vybraných externích titulků, pokud se má překládat celý dopředu.
    private var pretranslationSource: String? {
        let engine = PlaybackPreferences.translateEngine
        guard player.translating, engine.llm != nil else { return nil }
        return player.tracks.first { $0.type == "sub" && $0.selected }?.externalFile
    }

    /// Přeloží celý soubor titulků jazykovým modelem: nejdřív od aktuální pozice do konce, pak začátek.
    /// Po přeskoku pokračuje od nového místa. Výsledky jdou do stejné mapy jako živý překlad.
    private func pretranslate() async {
        pretranslationKeys = []
        pretranslation = nil
        guard let path = pretranslationSource, let target = PlaybackPreferences.translateTarget,
              let data = try? Data(contentsOf: URL(filePath: path)) else { return }
        let cues = SubtitleFile.parse(data, fileExtension: URL(filePath: path).pathExtension)
        guard !cues.isEmpty else { return }
        pretranslationKeys = Set(cues.map(\.text))
        let total = Set(cues.map(\.text)).count
        guard let provider = PlaybackPreferences.translateEngine.llm else { return }
        await pretranslateWithModel(cues, provider: provider, target: target, total: total)
    }

    /// Název díla pro jazykový model: „Troja (2004)“, u seriálu i řada a díl.
    private var workTitle: String {
        var title = context.item.name
        if let year = context.item.year, !year.isEmpty { title += " (\(year))" }
        if let season = context.season, let episode = context.episode {
            title += String(format: ", S%02dE%02d", season, episode)
            if context.title != context.item.name, !context.title.isEmpty { title += " \(context.title)" }
        }
        return title
    }

    /// Celý soubor titulků jazykovým modelem po dávkách: od aktuální pozice do konce, pak začátek.
    private func pretranslateWithModel(_ cues: [SubtitleCue], provider: LLMTranslator.Provider, target: String,
                                       total: Int, showsProgress: Bool = true) async {
        let ordered = cues.sorted { $0.start < $1.start }
        let keys = Set(cues.map(\.text))
        while !Task.isCancelled {
            if showsProgress { pretranslation = (keys.filter { translated[$0] != nil }.count, total) }
            let now = player.time - 1
            let ahead = ordered.filter { $0.start >= now && translated[$0.text] == nil }
            let behind = ordered.filter { $0.start < now && translated[$0.text] == nil }
            var seen = Set<String>()
            let queue = (ahead + behind).map(\.text).filter { seen.insert($0).inserted }
            guard !queue.isEmpty else { break }
            // Nejbližší repliky malou dávkou (odpověď za pár sekund), další velkou souběžně.
            let urgent = ahead.first.map { $0.start - player.time < 60 } ?? false
            let firstSize = urgent ? 15 : LLMTranslator.batchSize
            let first = Array(queue.prefix(firstSize))
            let second = Array(queue.dropFirst(firstSize).prefix(LLMTranslator.batchSize))
            let characters = cast.characters
            async let one = Self.translateBatch(first, provider: provider, target: target, characters: characters)
            async let two = Self.translateBatch(second, provider: provider, target: target, characters: characters)
            var failure: Error?
            for result in [await one, await two] {
                switch result {
                case .success(let pairs):
                    for (text, translation) in pairs where translated[text] == nil { translated[text] = translation }
                case .failure(let error): failure = failure ?? error
                }
            }
            if let failure {
                reportTranslationFailure(failure)
                // Dočasná chyba (přetížení, limit): počká a zkusí znovu.
                guard (failure as? LLMTranslator.LLMError)?.isTemporary == true else { break }
                try? await Task.sleep(for: .seconds(20))
                continue
            }
            if let translationKey { TranslationCache.save(translationKey, translated) }
        }
        if !Task.isCancelled, showsProgress { pretranslation = nil }
    }

    private static func translateBatch(_ lines: [String], provider: LLMTranslator.Provider, target: String,
                                       characters: [(name: String, gender: Gender)]) async -> Result<[(String, String)], Error> {
        guard !lines.isEmpty else { return .success([]) }
        do {
            try await LLMTranslator.shared.translate(batch: lines, provider: provider, target: target,
                                                     characters: characters)
            // Jen opravdu přeložené (repliku bez písmen nechá, jak je); zbytek se zkusí v další dávce.
            var pairs: [(String, String)] = []
            for line in lines {
                if !SubtitleText.hasLetters(line) {
                    pairs.append((line, line))
                } else if let translation = await LLMTranslator.shared.cached(line) {
                    pairs.append((line, translation))
                }
            }
            return .success(pairs)
        } catch {
            return .failure(error)
        }
    }

    // MARK: Titulky vložené ve videu dopředu z mezipaměti

    /// Vybraná vložená textová stopa titulků, která se čte z mezipaměti přehrávače dopředu.
    private var lookaheadTrack: Int? {
        guard player.translating, PlaybackPreferences.translateEngine != .onDevice,
              let track = player.tracks.first(where: { $0.type == "sub" && $0.selected }),
              track.externalFile == nil, track.isTextSubtitle else { return nil }
        return track.id
    }

    /// Čte titulky z načtené mezipaměti (minuty dopředu) po minutových úsecích a překládá je
    /// dřív, než je přehrávač ukáže. Po přeskoku začne od nového místa.
    private func readAhead() async {
        lookaheadCues = []
        lookaheadKeys = []
        guard lookaheadTrack != nil, let target = PlaybackPreferences.translateTarget else { return }
        let cache = player.cacheAccess
        let reader = SubtitleCacheReader { start, end, path in cache.dump(from: start, to: end, path: path) }
        var until = player.time
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(4))
            let now = player.time
            if until < now - 5 || until > now + 1800 { until = now }
            guard let cacheEnd = cache.cacheEnd(), cacheEnd - until >= 15 else { continue }
            let end = min(cacheEnd - 0.5, until + 180)
            guard let cues = await reader.cues(from: max(until - 1, 0), to: end), !Task.isCancelled else { continue }
            until = end
            var added = false
            for cue in cues where cue.end > now - 1
                && !lookaheadCues.contains(where: { $0.text == cue.text && abs($0.start - cue.start) < 1 }) {
                lookaheadCues.append(cue)
                lookaheadKeys.insert(cue.text)
                added = true
            }
            lookaheadCues.removeAll { $0.end < now - 120 }
            lookaheadCues.sort { $0.start < $1.start }
            if added { await translateAhead(target: target) }
        }
    }

    private func translateAhead(target: String) async {
        let engine = PlaybackPreferences.translateEngine
        let cues = lookaheadCues
        let total = Set(cues.map(\.text)).count
        if let provider = engine.llm {
            await pretranslateWithModel(cues, provider: provider, target: target, total: total, showsProgress: false)
        } else {
            var previous: [String] = []
            for cue in cues where cue.start >= player.time - 1 && translated[cue.text] == nil {
                guard !Task.isCancelled,
                      let result = try? await OnlineTranslator.translate(cue.text, to: target, engine: engine,
                                                                          context: previous) else { break }
                translated[cue.text] = result
                previous = Array((previous + [SubtitleText.flatten(cue.text)]).suffix(2))
            }
            if let translationKey { TranslationCache.save(translationKey, translated) }
        }
        // Titulky z přehrávače se můžou od těch z mezipaměti lišit formátováním.
        for cue in cues { if let result = translated[cue.text] { looseTranslated[SubtitleText.looseKey(cue.text)] = result } }
    }

    /// Postavy a rod herců z TMDB: jazykový model z nich pozná rod mluvčího a osloveného.
    private func loadCast() async {
        guard player.translating, PlaybackPreferences.translateEngine.llm != nil, let client = tmdb.client else { return }
        let item = context.item
        let lookup = TMDBClient.imdbID(in: item.id) ?? item.id
        guard let characters = try? await client.characters(id: lookup, type: item.type, name: item.name, year: item.year),
              !characters.isEmpty else { return }
        cast = CastGenders(characters: characters)
    }

    /// Chyba překladu se ukáže jednou, ne u každé repliky.
    private func reportTranslationFailure(_ error: Error? = nil) {
        guard !reportedTranslationError else { return }
        reportedTranslationError = true
        if let error = error as? LLMTranslator.LLMError {
            let fallback = OnlineTranslator.deeplKey != nil ? "dočasně překládá DeepL" : "repliky zatím zůstanou v originále"
            player.subtitleError = error.isTemporary
                ? "\(PlaybackPreferences.translateEngine.name) je teď nedostupný (\(error.localizedDescription)), \(fallback)."
                : "Překlad se nepodařil: \(error.localizedDescription)"
        } else {
            player.subtitleError = "Část titulků se nepodařilo přeložit, zůstanou v originále."
        }
    }

    private var remaining: Double { player.duration - player.currentTime }

    /// Další díl se hledá s předstihem, aby byl odkaz připravený.
    private var fetchNext: Bool {
        player.hasEnded || (player.duration > 60 && remaining <= Double(max(PlaybackPreferences.nextSeconds + 30, 90)))
    }

    /// Tlačítko se ukáže podle Nastavení → Přehrávač → Zobrazit další díl.
    private var showNextButton: Bool {
        player.hasEnded || (player.duration > 60 && remaining <= Double(PlaybackPreferences.nextSeconds))
    }

    private var nearEnd: Bool {
        player.hasEnded || (player.duration > 60 && player.currentTime > player.duration * 0.9)
    }

    private func scrobble(_ action: TraktService.ScrobbleAction) {
        trakt.scrobble(action, context, progress: progress)
    }

    private var controls: some View {
        VStack {
            HStack {
                Button("Zavřít", systemImage: "xmark") { dismiss() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                Text(context.title).font(.headline).lineLimit(1)
                if player.isHDR {
                    Text("HDR")
                        .font(.caption2.weight(.heavy))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.white.opacity(0.7), lineWidth: 1))
                        .accessibilityLabel(MPVPlayer.hdrEnabled ? "HDR passthrough" : "HDR mapované do SDR")
                }
                Spacer()
                if PiPController.isSupported && player.isLoaded {
                    Button("Obraz v obraze", systemImage: "pip.enter") { player.startPiP() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.glass)
                }
                TrackMenus(player: player, subtitles: subtitles)
            }
            if let message = player.subtitleError {
                Text(message).font(.caption).padding(8).glassEffect()
                    .onTapGesture { player.subtitleError = nil }
            }
            if let pretranslation, pretranslation.done < pretranslation.total {
                Label("Překládám titulky dopředu: \(pretranslation.done) z \(pretranslation.total)",
                      systemImage: "character.book.closed")
                    .font(.caption).padding(8).glassEffect()
            }
            if player.pip.isStarting {
                Label("Spouštím obraz v obraze…", systemImage: "pip.enter")
                    .font(.caption).padding(8).glassEffect()
            }
            if let message = player.pip.message {
                Text(message).font(.caption).padding(8).glassEffect()
                    .onTapGesture { player.pip.message = nil }
            }
            Spacer()
            if player.error == nil {
                HStack(spacing: 32) {
                    control("O 10 s zpět", "gobackward.10") { player.skip(-10) }
                    control(player.isPaused ? "Přehrát" : "Pozastavit",
                            player.isPaused ? "play.fill" : "pause.fill") { player.togglePause() }
                    control("O 10 s vpřed", "goforward.10") { player.skip(10) }
                }
                Spacer()
                HStack {
                    Text(format(scrub ?? player.time))
                    Slider(value: Binding(get: { scrub ?? min(player.time, max(player.duration, 0)) },
                                          set: { scrub = $0 }),
                           in: 0...max(player.duration, 1)) { editing in
                        if !editing, let target = scrub {
                            player.seek(to: target)
                            scrub = nil
                            interaction += 1
                        }
                    }
                    .disabled(player.duration <= 0)
                    Text(format(player.duration))
                }
                .font(.caption.monospacedDigit())
            }
        }
        .padding()
    }

    private func control(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
            interaction += 1
        } label: {
            Image(systemName: symbol).font(.title).frame(width: 44, height: 44)
        }
        .buttonStyle(.glass)
        .accessibilityLabel(title)
    }

    private func saveProgress() {
        guard player.isLoaded, player.error == nil, !player.hasEnded else { return }
        watch.update(context, position: player.currentTime, duration: player.duration)
    }

    private func format(_ seconds: Double) -> String {
        let total = Int(max(seconds, 0))
        return Duration.seconds(total).formatted(.time(pattern: total >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

/// Samostatný pohled, aby se otevřené nabídky nepřekreslovaly s každou změnou času.
private struct TrackMenus: View {
    let player: MPVPlayer
    let subtitles: [SubtitleItem]

    var body: some View {
        HStack {
            Menu {
                ForEach(player.tracks.filter { $0.type == "audio" }) { track in
                    item(track.label, selected: track.selected) { player.selectAudio(track.id) }
                }
            } label: {
                Image(systemName: "waveform").frame(width: 28, height: 28)
            }
            .accessibilityLabel("Zvuk")

            Menu {
                let embedded = player.tracks.filter { $0.type == "sub" }
                item("Vypnuto", selected: !embedded.contains(where: \.selected)) { player.selectSubtitle(nil) }
                ForEach(embedded) { track in
                    item(track.label, selected: track.selected) { player.selectSubtitle(track.id) }
                }
                if !subtitles.isEmpty {
                    Menu("Externí") {
                        ForEach(Array(subtitles.enumerated()), id: \.offset) { index, subtitle in
                            Button("\(subtitle.languageName) (\(index + 1))") {
                                Task { await player.addSubtitle(subtitle) }
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "captions.bubble").frame(width: 28, height: 28)
            }
            .accessibilityLabel("Titulky")

            Menu {
                ForEach([0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { speed in
                    Button("\(speed.formatted())×") { player.setSpeed(speed) }
                }
            } label: {
                Image(systemName: "speedometer").frame(width: 28, height: 28)
            }
            .accessibilityLabel("Rychlost")
        }
        .buttonStyle(.glass)
    }

    private func item(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }
}

/// Přeložené titulky kreslené aplikací (vlastní titulky mpv jsou při překladu schované).

private struct TranslatedSubtitle: View {
    let text: String
    let raised: Bool
    var original: String? = nil

    var body: some View {
        let background = PlaybackPreferences.subtitleBackground
        VStack(spacing: 4) {
            subtitle(background: background)
            if let original {
                // Originál menším a slabším písmem, ať nepřebíjí překlad.
                Text(original)
                    .font(.system(size: 14 * PlaybackPreferences.subtitleSize))
                    .foregroundStyle(PlaybackPreferences.color(PlaybackPreferences.subtitleColor).opacity(0.75))
                    .multilineTextAlignment(.center)
                    .shadow(color: .black, radius: background ? 0 : 2)
                    .padding(.horizontal, background ? 8 : 0)
                    .padding(.vertical, background ? 2 : 0)
                    .background(background ? Color.black.opacity(0.6) : .clear, in: .rect(cornerRadius: 5))
            }
        }
        .padding(.horizontal, 40)
        .padding(.bottom, raised ? 90 : 24 + CGFloat(100 - PlaybackPreferences.subtitlePosition) * 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(.easeOut(duration: 0.2), value: raised)
    }

    private func subtitle(background: Bool) -> some View {
        Text(text)
            .font(.system(size: 20 * PlaybackPreferences.subtitleSize,
                          weight: PlaybackPreferences.subtitleBold ? .semibold : .regular))
            .foregroundStyle(PlaybackPreferences.color(PlaybackPreferences.subtitleColor))
            .multilineTextAlignment(.center)
            .shadow(color: .black, radius: background ? 0 : 2)
            .shadow(color: .black.opacity(0.8), radius: background ? 0 : 4)
            .padding(.horizontal, background ? 10 : 0)
            .padding(.vertical, background ? 4 : 0)
            .background(background ? Color.black.opacity(0.6) : .clear, in: .rect(cornerRadius: 6))
    }
}
