import SwiftUI
import Translation

struct PlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.closePlayer) private var closePlayer
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AddonStore.self) private var addons
    @Environment(WatchStore.self) private var watch
    @Environment(TraktService.self) private var trakt
    @Environment(TMDBSettings.self) private var tmdb

    let playback: Playback
    let onNext: (Playback) -> Void

    private var context: PlaybackContext { playback.context }

    @State private var player = MPVPlayer()
    /// Zátěž zařízení pro diagnostiku (měří se jen při zobrazené diagnostice).
    @State private var load = SystemLoad()
    @State private var subtitles: [SubtitleItem] = []
    /// Skutečná adresa videa (u Webshare odkaz vyžádaný z telefonu).
    @State private var playURL: URL?
    /// Otevřené panely (titulky, zvuk, rychlost): mezitím se ovládání neschovává.
    @State private var subtitlePanel = false
    @State private var audioPanel = false
    @State private var speedPanel = false
    private var panelOpen: Bool { subtitlePanel || audioPanel || speedPanel }
    /// Nalezené titulky z OpenSubtitles (nabídka titulků) a zda se právě hledá.
    @State private var openSubtitles: [OpenSubtitles.Subtitle] = []
    @State private var searchingOpenSubtitles = false
    /// Stažené titulky: sedí (true) / nesedí (false) na délku videa; nestažené tu nejsou.
    @State private var openVerdicts: [Int: Bool] = [:]
    @State private var showControls = true
    @State private var interaction = 0
    @State private var scrub: Double?
    @State private var next: Playback?
    /// Úvod, shrnutí, upoutávka a začátek titulků (kapitoly, databáze, titulky).
    @State private var segments: [SkipSegment] = []
    /// Úseky už jednou přeskočené samy (po přetočení zpět se znovu nepřeskakují).
    @State private var autoSkipped: Set<Double> = []
    /// Zastavení přehrávání na pozadí, když okno PiP nenaskočí.
    @State private var backgroundFallback: Task<Void, Never>?
    /// Stav vestavěného torrentového klienta během načítání.
    @State private var torrentStatus: String?
    /// Úseky už poslané na server (každý jednou za přehrání).
    @State private var reported: Set<String> = []
    /// Druhy úseků, které už Stream Cinema pro tuto verzi videa má (ty se neposílají);
    /// nil = odpověď ještě nepřišla.
    @State private var sccKinds: Set<SkipSegment.Kind>?
    /// Výsledek posledního odeslání na server (diagnostika).
    @State private var shareStatus = ""
    /// Poslední výsledek rozpoznání ze snímku (diagnostika).
    @State private var visionStatus = ""
    @AppStorage(PlaybackPreferences.skipDiagnosticsKey) private var showsSkipDiagnostics = false
    @State private var nextResolved = false
    @State private var appliedRemoteProgress = false
    @State private var translation: TranslationSession.Configuration?
    @State private var translated: [String: String] = [:]
    @State private var translationKey: String?
    /// Texty titulků ze souboru, který se překládá celý dopředu (offline model).
    @State private var pretranslationKeys: Set<String> = []
    /// Titulky vložené ve videu přečtené z mezipaměti dopředu a jejich překlady podle volného klíče.
    @State private var lookaheadCues: [SubtitleCue] = []
    @State private var lookaheadKeys: Set<String> = []
    @State private var looseTranslated: [String: String] = [:]
    @State private var pretranslation: (done: Int, total: Int)?
    @State private var reportedTranslationError = false
    /// Postavy a jejich rod z TMDB (nápověda rodu pro offline překlad).
    @State private var cast = CastGenders()
    /// Rozpoznání hlasu (muž, nebo žena) v úsecích titulků, je-li zapnuté.
    @State private var voice: VoiceAnalyzer?
    /// Co se zjistilo o replikách (mluvčí, oslovený, otisk hlasu), sdílené živým překladem a předpřekladem,
    /// které se u sousedních replik střídají.
    @State private var speakerMemory = SpeakerMemory()
    /// Co se u titulku rozpoznalo (hlas, mluvčí, oslovený, jména); jen s diagnostikou v Nastavení.
    @State private var speakerInfo: [String: String] = [:]
    private let showsDiagnostics = SpeakerDiagnostics.isEnabled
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
                                       ? line.text : nil,
                                   detail: showsDiagnostics ? speakerInfo[line.text] ?? (translated[line.text] == nil
                                       ? "čeká na překlad" : "bez rozpoznání (přeloženo dřív)") : nil)
                    .allowsHitTesting(false)
            }

            // Ovládání se jen zprůhlední, aby se při skrytí nezavřela otevřená nabídka.
            controls
                .opacity(visible ? 1 : 0)
                .allowsHitTesting(visible)

            if let torrentStatus, !player.isLoaded || player.isBuffering {
                Label(torrentStatus, systemImage: "arrow.down.circle")
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.black.opacity(0.55), in: .capsule)
                    .padding(.bottom, 120)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .allowsHitTesting(false)
            }

            if showsSkipDiagnostics {
                Text(skipDiagnosticsText + (StreamResolver.lastReport.map { "\n" + $0 } ?? "") + "\n" + load.summary)
                    .font(.caption2.monospaced())
                    .task { await load.run(player: "MPV", title: context.title) }
                    .padding(8)
                    .background(.black.opacity(0.6), in: .rect(cornerRadius: 8))
                    .padding(.top, 60)
                    .padding(.leading)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .allowsHitTesting(false)
            }

            if let next, showNextButton {
                Button("Další díl", systemImage: "forward.end.fill") {
                    // Kde uživatel odešel na další díl, tam u tohoto seriálu začínají titulky.
                    if !player.hasEnded, player.duration > 0, context.season != nil {
                        SkipSegments.Learned.remember(series: context.item.id, beforeEnd: player.duration - player.currentTime)
                    }
                    onNext(next)
                }
                    .buttonStyle(.glassProminent)
                    .padding(.trailing)
                    .padding(.bottom, 64)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            } else if let skip = currentSkip {
                Button(skip.skipTitle, systemImage: "forward.fill") { player.seek(to: skip.end ?? player.duration) }
                    .buttonStyle(.glass)
                    .padding(.trailing)
                    .padding(.bottom, 64)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .transition(.opacity)
            }
        }
        .statusBarHidden(!visible)
        .persistentSystemOverlays(visible ? .automatic : .hidden)
        // Překlad titulků na zařízení (Apple Translation); jazyk titulků se pozná sám.
        .translationTask(translation) { session in
            await translateLoop { text, _, _, _ in try await session.translate(text).targetText }
        }
        // Google, DeepL nebo offline model, řádek po řádku s předstihem.
        .task {
            guard player.translating, PlaybackPreferences.activeEngine != .onDevice,
                  let target = PlaybackPreferences.activeTarget else { return }
            let engine = PlaybackPreferences.activeEngine
            if engine == .offline { await OfflineTranslator.shared.prewarm() }
            if let provider = engine.llm {
                await LLMTranslator.shared.reset()
                // Jazykový model: po celých titulcích, s dalšími nepřeloženými v jedné dávce.
                await translateLoop(wholeCues: true) { text, context, _, _ in
                    do {
                        return try await LLMTranslator.shared.translate(text, upcoming: upcomingLines(), provider: provider,
                                                                        target: target, characters: cast.characters)
                    } catch {
                        // Přetížený model nebo limit: replika se přeloží Googlem, ať nezůstane v originále.
                        reportTranslationFailure(error)
                        return try await OnlineTranslator.translate(text, to: target, engine: .google, context: context)
                    }
                }
                return
            }
            await translateLoop { text, context, newScene, hint in
                if engine == .offline {
                    return try await OfflineTranslator.shared.translate(text, to: target, scene: "live",
                                                                        newScene: newScene, urgent: true, hint: hint,
                                                                        names: cast.givenNames)
                }
                return try await OnlineTranslator.translate(text, to: target, engine: engine, context: context)
            }
        }
        // Offline model přeloží celý soubor externích titulků dopředu, od aktuální pozice.
        // Znovu se spustí, až se načtou postavy z TMDB (nápověda rodu).
        .task(id: "\(pretranslationSource ?? "")|\(cast.isEmpty)") { await pretranslate() }
        // Vložené titulky (MKV) z mezipaměti přehrávače na minuty dopředu.
        .task(id: "\(lookaheadTrack ?? -1)|\(cast.isEmpty)") { await readAhead() }
        .task { await loadCast() }
        .task {
            if player.translating, let target = PlaybackPreferences.activeTarget {
                let engine = PlaybackPreferences.activeEngine
                let store = OfflineModelStore.shared
                // Překlady s kontextem, nápovědou rodu, skloňováním a hlasem se liší, ukládají se zvlášť.
                let usesVoice = OfflineTranslator.usesGenderHints && VoiceGenderSettings.isEnabled
                    && VoiceModelStore.isInstalledOnDisk
                let formality = [-1: "t", 1: "v"][OfflineTranslator.formalityPreference] ?? ""
                let model = engine == .offline
                    ? "\(store.installedVariant?.rawValue ?? "")v\(store.installedVersion)\(OfflineTranslator.usesContext ? "c" : "")\(OfflineTranslator.usesGenderHints ? "g" : "")\(OfflineTranslator.declinesNames ? "n" : "")\(usesVoice ? "h" : "")\(formality)" : ""
                let key = TranslationCache.key(video: context.key + model, engine: engine, target: target)
                translationKey = key
                // S diagnostikou se nic nenačítá, ať se každá replika rozpozná znovu a je vidět výsledek.
                if !showsDiagnostics {
                    translated.merge(TranslationCache.load(key)) { current, _ in current }
                }
            }
            if player.translating, PlaybackPreferences.activeEngine == .offline, OfflineTranslator.usesGenderHints,
               VoiceGenderSettings.isEnabled, VoiceModelStore.isInstalledOnDisk {
                let cache = player.cacheAccess
                voice = VoiceAnalyzer { start, end, path in cache.dump(from: start, to: end, path: path) }
            }
            if player.translating, PlaybackPreferences.activeEngine == .onDevice,
               let target = PlaybackPreferences.activeTarget {
                translation = TranslationSession.Configuration(source: nil, target: Locale.Language(identifier: target))
            }
            // Webshare přes Stream Cinema: odkaz se vyžádá z telefonu (je vázaný na IP adresu).
            do {
                playURL = try await StreamResolver.resolve(playback.url)
            } catch {
                player.error = error.localizedDescription
                return
            }
            player.load(url: playURL ?? playback.url, headers: playback.headers, start: watch.position(for: context))
            subtitles = playback.subtitles
            // Adresa vlastního souboru se addonům neposílá.
            guard context.item.type != WebDAVFile.type else { return }
            subtitles += await addons.subtitles(type: context.item.type, id: context.videoID)
        }
        .task(id: interaction) {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled && !player.isPaused && scrub == nil && !panelOpen { showControls = false }
        }
        // Po zavření panelu titulků běží odpočet skrytí ovládání znovu od začátku.
        .onChange(of: panelOpen) { if !panelOpen { showControls = true; interaction += 1 } }
        .onChange(of: Int(player.currentTime / 5)) { saveProgress() }
        // Rozkoukané na jiném zařízení (Trakt) se dohledá, až je známá délka.
        .onChange(of: player.duration) {
            guard !appliedRemoteProgress, player.duration > 0 else { return }
            appliedRemoteProgress = true
            if let fraction = watch.remoteProgress(for: context) { player.seek(to: player.duration * fraction) }
        }
        // OpenSubtitles: až je známá délka videa (podle ní se ověří, že titulky sedí).
        .task(id: player.duration > 0) {
            guard player.duration > 0, OpenSubtitlesSettings.isConfigured, context.item.type != WebDAVFile.type else { return }
            // Dřív stažené titulky, které sedí, se nabídnou mezi stopami (bez stahování a bez výběru).
            // Naposledy použité se rovnou zapnou (byla to tvoje volba).
            let last = await OpenSubtitles.shared.lastUsed(for: context.videoID)
            for pick in await OpenSubtitles.shared.downloaded(for: context.videoID, duration: player.duration) {
                let name = pick.subtitle.language == "und" ? "" : " · \(pick.subtitle.languageName)"
                player.addSubtitleFile(pick.file, title: "OpenSubtitles\(name)",
                                       lang: pick.subtitle.language, select: pick.subtitle.fileID == last)
            }
            guard OpenSubtitlesSettings.autoSearch else { return }
            await searchOpenSubtitles(auto: true)
        }
        .onChange(of: player.isLoaded) { if player.isLoaded { scrobble(.start) } }
        .onChange(of: playing) {
            guard player.isLoaded, !player.hasEnded else { return }
            scrobble(playing ? .start : .pause)
        }
        // Snímek pro okno PiP z mezipaměti (každých pár sekund), aby se při odchodu na plochu otevřelo hned.
        .task(id: pipFramesWatch) {
            guard pipFramesWatch else { return }
            let cache = player.cacheAccess
            let grabber = FrameGrabber { start, end, path in cache.dump(from: start, to: end, path: path) }
            while !Task.isCancelled {
                if let frame = await grabber.pixelBuffer(near: player.currentTime) { player.pip.preparedFrame = frame }
                try? await Task.sleep(for: .seconds(8))
            }
        }
        // Vestavěný torrent: stav připojení, dokud se video nerozběhne.
        .task {
            await watchTorrentStatus()
        }
        // Úvod a titulky: kapitoly + databáze, jakmile je známá délka videa.
        .task(id: player.duration > 0) {
            guard player.duration > 0, PlaybackPreferences.skipSegments else { return }
            await loadSegments()
        }
        // Konec dialogů v titulcích (doplní začátek titulků, když ho nic jiného nemá).
        .task(id: externalSubtitleKey) {
            guard player.duration > 0, PlaybackPreferences.skipSegments,
                  !segments.contains(where: { $0.kind == .credits && !$0.isEstimate }) else { return }
            try? await Task.sleep(for: .seconds(1))
            if let credits = SkipSegments.creditsFromSubtitles(player.externalSubtitleCues(), duration: player.duration) {
                segments = SkipSegments.merge([segments.filter { !$0.isEstimate }, [credits]])
            }
        }
        // Vložené titulky ke konci: z mezipaměti se čte, kde končí poslední dialog.
        .task(id: embeddedCreditsWatch) {
            guard embeddedCreditsWatch else { return }
            await watchEmbeddedCredits()
        }
        // Snímky ke konci: rozpoznání textu (Vision) pozná začínající titulky.
        .task(id: visionCreditsWatch) {
            guard visionCreditsWatch else { return }
            await watchVisionCredits()
        }
        // Vlastní zjištění (kapitoly, titulky, snímky) se pošlou do Stream Cinema pro ostatní zařízení.
        .onChange(of: segments) { _, list in shareSegments(list) }
        .onChange(of: sccKinds) { _, _ in shareSegments(segments) }
        // Rozpoznaný začátek titulků se zapamatuje pro další díly seriálu.
        .onChange(of: segments.first { $0.kind == .credits && !$0.isEstimate }?.start) { _, start in
            guard let start, context.season != nil, player.duration > start else { return }
            SkipSegments.Learned.remember(series: context.item.id, beforeEnd: player.duration - start)
        }
        // Samo přeskočit úvod a shrnutí (každý úsek jen jednou).
        .onChange(of: currentSkip?.start) { _, start in
            guard let start, let skip = currentSkip, PlaybackPreferences.autoSkip,
                  skip.kind != .credits, !autoSkipped.contains(start) else { return }
            autoSkipped.insert(start)
            player.seek(to: skip.end ?? player.duration)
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
            if let next, PlaybackPreferences.autoplayNext { onNext(next) } else { close() }
        }
        .onChange(of: scenePhase) { handleScenePhase() }
        .onDisappear {
            if isTorrent { TorrentEngine.stopAll() }
            if let translationKey { TranslationCache.save(translationKey, translated) }
            saveProgress()
            if player.isLoaded && !player.hasEnded {
                trakt.scrobble(.stop, context, progress: progress)
            }
            player.stop()
        }
    }

    private var visible: Bool { showControls || player.isPaused || player.error != nil || panelOpen }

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
                               _ translate: (String, [String], Bool, GenderHint) async throws -> String) async {
        var history: [String] = []
        var lastEnd = -Double.infinity
        var speakers = SpeakerTracker()
        while !Task.isCancelled {
            let now = player.time
            // Titulky už v cílovém jazyce (např. české z OpenSubtitles) se jen zobrazí.
            if selectedSubtitleInTarget {
                for line in player.subtitleLines where translated[line.text] == nil { translated[line.text] = line.text }
                try? await Task.sleep(for: .milliseconds(100))
                continue
            }
            // Překlad titulku přečteného z mezipaměti s jiným formátováním.
            if !looseTranslated.isEmpty {
                for line in player.subtitleLines where translated[line.text] == nil {
                    if let known = looseTranslated[SubtitleText.looseKey(line.text)] { translated[line.text] = known }
                }
            }
            // Řádky ze souboru překládá předpřeklad; tady jen ty, které by jinak nestihl.
            guard let group = SubtitleGrouping.nextGroup(player.subtitleLines, time: now, isDone: { text in
                translated[text] != nil || (pretranslationKeys.contains(text) || lookaheadKeys.contains(text))
                    && (player.subtitleLines.first { $0.text == text }?.start ?? 0) - now > 3
            }) else {
                try? await Task.sleep(for: .milliseconds(60))
                continue
            }
            // Po delší pauze (střih, přeskok) začíná nová scéna a starý kontext by mátl.
            if group[0].start - lastEnd > 20 || group[0].start < lastEnd - 1 {
                history.removeAll()
                speakers.reset()
            }
            let context = history
            var newScene = history.isEmpty
            speakers.cast = cast
            await waitForCache(group)
            let heard = await voice?.analyze(from: group[0].start, to: group[group.count - 1].end)
            let next = await nextVoice(after: group, in: player.subtitleLines)
            speakers.earlierPrints = speakerMemory.earlierPrints(before: group[0].start)
            speakers.previous = await previousRecord(before: group, in: player.subtitleLines)
            let before = speakers.previous
            let hint = speakers.hint(for: group, voice: heard?.recognized, voicePrint: heard?.voicePrint,
                                     next: next?.recognized, nextPrint: next?.voicePrint)
            if let record = speakers.previous, let last = group.last { speakerMemory.store(record, text: last.text) }
            describe(group, heard: heard, next: next, before: before, hint: hint, speakers: speakers)
            var results: [String]?
            if wholeCues {
                results = []
                for cue in group {
                    guard let part = try? await translate(cue.text, context, newScene, hint) else {
                        results = nil
                        break
                    }
                    results?.append(part)
                }
            } else {
                results = await SubtitleGrouping.translate(group) { text in
                    defer { newScene = false }
                    return try await translate(text, context, newScene, hint)
                }
            }
            history = Array((history + group.map { SubtitleText.flatten($0.text) }).suffix(3))
            lastEnd = group.last?.end ?? lastEnd
            // Když překlad selže, zůstane původní text a znovu se nezkouší.
            if results == nil { reportTranslationFailure() }
            for (line, part) in zip(group, results ?? group.map(\.text)) where translated[line.text] == nil {
                translated[line.text] = part
            }
        }
    }

    /// Soubor vybraných externích titulků, pokud se má překládat celý dopředu.
    private var pretranslationSource: String? {
        let engine = PlaybackPreferences.activeEngine
        guard player.translating, engine == .offline || engine.llm != nil, !selectedSubtitleInTarget else { return nil }
        return player.tracks.first { $0.type == "sub" && $0.selected }?.externalFile
    }

    /// Přeloží celý soubor titulků offline modelem: nejdřív od aktuální pozice do konce, pak začátek.
    /// Po přeskoku pokračuje od nového místa. Výsledky jdou do stejné mapy jako živý překlad.
    private func pretranslate() async {
        pretranslationKeys = []
        pretranslation = nil
        guard let path = pretranslationSource, let target = PlaybackPreferences.activeTarget,
              let data = try? Data(contentsOf: URL(filePath: path)) else { return }
        let cues = SubtitleFile.parse(data, fileExtension: URL(filePath: path).pathExtension)
        guard !cues.isEmpty else { return }
        pretranslationKeys = Set(cues.map(\.text))
        let total = Set(cues.map(\.text)).count
        if let provider = PlaybackPreferences.activeEngine.llm {
            await pretranslateWithModel(cues, provider: provider, target: target, total: total)
            return
        }
        await pretranslateOffline(cues, target: target, total: total)
    }

    /// Offline model po skupinách replik (s nápovědou rodu a hlasem), od aktuální pozice.
    /// - `showsProgress`: ukazovat průběh (u titulků čtených z mezipaměti ne, ty přibývají).
    private func pretranslateOffline(_ cues: [SubtitleCue], target: String, total: Int,
                                     showsProgress: Bool = true) async {
        let keys = Set(cues.map(\.text))
        await OfflineTranslator.shared.prewarm()
        var lastEnd = -Double.infinity
        var speakers = SpeakerTracker(cast: cast)
        while !Task.isCancelled {
            if showsProgress { pretranslation = (keys.filter { translated[$0] != nil }.count, total) }
            guard let group = SubtitleGrouping.nextGroup(cues, time: player.time, isDone: { translated[$0] != nil },
                                                         complete: true, from: player.time - 1) else { break }
            // S rozpoznáním hlasu jen tak daleko dopředu, kam sahá mezipaměť přehrávače
            // (zvuk úseku se bere z ní).
            if voice != nil, group[0].start > player.time + 6 {
                try? await Task.sleep(for: .seconds(1))
                continue
            }
            var newScene = group[0].start - lastEnd > 20 || group[0].start < lastEnd - 1
            if newScene { speakers.reset() }
            await waitForCache(group)
            let heard = await voice?.analyze(from: group[0].start, to: group[group.count - 1].end)
            let next = await nextVoice(after: group, in: cues)
            speakers.earlierPrints = speakerMemory.earlierPrints(before: group[0].start)
            speakers.previous = await previousRecord(before: group, in: cues)
            let before = speakers.previous
            let hint = speakers.hint(for: group, voice: heard?.recognized, voicePrint: heard?.voicePrint,
                                     next: next?.recognized, nextPrint: next?.voicePrint)
            if let record = speakers.previous, let last = group.last { speakerMemory.store(record, text: last.text) }
            describe(group, heard: heard, next: next, before: before, hint: hint, speakers: speakers)
            let results = await SubtitleGrouping.translate(group) { text in
                defer { newScene = false }
                return try await OfflineTranslator.shared.translate(text, to: target, scene: "file",
                                                                    newScene: newScene, hint: hint, names: cast.givenNames)
            }
            lastEnd = group.last?.end ?? lastEnd
            guard let results else {
                reportTranslationFailure()
                break
            }
            for (cue, part) in zip(group, results) where translated[cue.text] == nil {
                translated[cue.text] = part
            }
        }
        if !Task.isCancelled, showsProgress { pretranslation = nil }
        if let translationKey { TranslationCache.save(translationKey, translated) }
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
            let batch = (ahead + behind).map(\.text).filter { seen.insert($0).inserted }
                .prefix(LLMTranslator.batchSize)
            guard !batch.isEmpty else { break }
            do {
                let results = try await LLMTranslator.shared.translate(batch: Array(batch), provider: provider,
                                                                       target: target, characters: cast.characters)
                for (text, result) in zip(batch, results) where translated[text] == nil {
                    translated[text] = result
                }
            } catch {
                reportTranslationFailure(error)
                // Dočasná chyba (přetížení, limit): počká a zkusí znovu, blízké repliky zatím přeloží Google.
                guard (error as? LLMTranslator.LLMError)?.isTemporary == true else { break }
                try? await Task.sleep(for: .seconds(30))
                continue
            }
            if let translationKey { TranslationCache.save(translationKey, translated) }
        }
        if !Task.isCancelled, showsProgress { pretranslation = nil }
    }

    // MARK: Titulky vložené ve videu dopředu z mezipaměti

    /// Vybraná vložená textová stopa titulků, která se čte z mezipaměti přehrávače dopředu.
    private var lookaheadTrack: Int? {
        guard player.translating, PlaybackPreferences.activeEngine != .onDevice, !selectedSubtitleInTarget,
              let track = player.tracks.first(where: { $0.type == "sub" && $0.selected }),
              track.externalFile == nil, track.isTextSubtitle else { return nil }
        return track.id
    }

    /// Čte titulky z načtené mezipaměti (minuty dopředu) po minutových úsecích a překládá je
    /// dřív, než je přehrávač ukáže. Po přeskoku začne od nového místa.
    private func readAhead() async {
        lookaheadCues = []
        lookaheadKeys = []
        guard lookaheadTrack != nil, let target = PlaybackPreferences.activeTarget else { return }
        let cache = player.cacheAccess
        let reader = SubtitleCacheReader { start, end, path in cache.dump(from: start, to: end, path: path) }
        var until = player.time
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(4))
            let now = player.time
            if until < now - 5 || until > now + 1800 { until = now }
            guard let cacheEnd = cache.cacheEnd(), cacheEnd - until >= 15 else { continue }
            let end = min(cacheEnd - 0.5, until + 60)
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
        let engine = PlaybackPreferences.activeEngine
        let cues = lookaheadCues
        let total = Set(cues.map(\.text)).count
        if let provider = engine.llm {
            await pretranslateWithModel(cues, provider: provider, target: target, total: total, showsProgress: false)
        } else if engine == .offline {
            await pretranslateOffline(cues, target: target, total: total, showsProgress: false)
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

    /// S rozpoznáním hlasu se počká, až je replika do 5 s: zvuk se bere z mezipaměti přehrávače
    /// a dál dopředu v ní ještě nemusí být. Na překlad to stačí s rezervou.
    private func waitForCache(_ group: [SubtitleCue]) async {
        guard voice != nil else { return }
        while !Task.isCancelled, group[0].start - player.time > 5, group[0].start - player.time < 60 {
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Hlas repliky, která hned následuje (do 4 s): kdo odpovídá, bývá oslovený.
    private func nextVoice(after group: [SubtitleCue], in lines: [SubtitleCue]) async -> VoiceAnalyzer.Result? {
        guard let voice, let end = group.last?.end,
              let next = lines.filter({ $0.start >= end - 0.1 && $0.start - end <= 4 && !group.contains($0) })
                .min(by: { $0.start < $1.start }) else { return nil }
        // Následující replika ještě nemusí být v mezipaměti; chvíli se na ni počká.
        var result = await voice.analyze(from: next.start, to: next.end)
        for _ in 0..<4 {
            guard case .noAudio = result.status, !Task.isCancelled else { break }
            try? await Task.sleep(for: .milliseconds(500))
            result = await voice.analyze(from: next.start, to: next.end)
        }
        return result
    }

    /// Předchozí replika, na kterou se navazuje: co se o ní zjistilo, když už se překládala (třeba
    /// druhou smyčkou), jinak aspoň její hlas.
    private func previousRecord(before group: [SubtitleCue], in lines: [SubtitleCue]) async -> SpeakerTracker.Previous? {
        guard let first = group.first,
              let previous = lines.filter({ $0.start < first.start && $0.end <= first.start + 1 && !group.contains($0) })
                .max(by: { $0.end < $1.end }),
              first.start - previous.end <= SpeakerTracker.voicedReplyGap else { return nil }
        // Záznam z rozpoznání té repliky (podle textu; časy z přehrávače se můžou lišit od souboru).
        if let known = speakerMemory.record(text: previous.text, near: previous.end) { return known }
        // Bez záznamu aspoň hlas, ale jen dokud je replika čerstvá: zvuk starší repliky z mezipaměti
        // přehrávače už nemusí sedět.
        guard let voice, player.time - previous.end < 2 else { return nil }
        let heard = await voice.analyze(from: previous.start, to: previous.end)
        guard let gender = heard.recognized else { return nil }
        return SpeakerTracker.Previous(end: previous.end, speaker: gender, addressee: nil, addresseeName: nil,
                                       speakerCertain: true, addresseeCertain: false, voicePrint: heard.voicePrint,
                                       text: "(hlas) " + String(SubtitleText.flatten(previous.text).prefix(16)))
    }

    /// Diagnostika pod titulkem: co se rozpoznalo a odkud.
    private func describe(_ group: [SubtitleCue], heard: VoiceAnalyzer.Result?, next: VoiceAnalyzer.Result?,
                          before: SpeakerTracker.Previous?, hint: GenderHint, speakers: SpeakerTracker) {
        guard showsDiagnostics else { return }
        func name(_ gender: Gender) -> String { gender == .female ? "žena" : "muž" }
        var parts: [String] = []
        if let heard { parts.append(heard.summary) } else if PlaybackPreferences.activeEngine == .offline {
            parts.append(VoiceGenderSettings.isEnabled ? "hlas: model nestažen" : "hlas: vypnuto")
        }
        if let speaker = hint.speaker {
            parts.append("mluví \(name(speaker)) (\(speakers.speakerSource?.rawValue ?? "?"))")
        }
        if let addressee = hint.addressee {
            parts.append("k: \(name(addressee)) (\(speakers.addresseeSource?.rawValue ?? "?"))")
        }
        // Podobnost otisku hlasu s předchozí a následující replikou (1 = stejný hlas).
        var similarity = [("předtím", speakers.similarities.previous), ("další", speakers.similarities.next)]
            .compactMap { label, value in value.map { "\(label) \(String(format: "%.2f", $0))" } }
        if let contrast = speakers.previousContrast {
            similarity.append("rozdíl \(String(format: "%.2f", contrast))")
        }
        if !similarity.isEmpty { parts.append("shoda hlasu: " + similarity.joined(separator: ", ")) }
        // Na kterou repliku se navazovalo a co o ní bylo známo.
        if let before, let first = group.first {
            let who = before.speaker.map(name) ?? "?"
            parts.append("před \(String(format: "%.1f", first.start - before.end)) s: \(who) „\(before.text ?? "")…“")
        }
        // Proč se nepoužil hlas následující repliky (kdo odpoví).
        if let next, next.recognized == nil, hint.addressee == nil {
            parts.append("další " + next.summary)
        }
        let names = NameDeclension.substitute(SubtitleText.flatten(group.map(\.text).joined(separator: " ")),
                                              names: OfflineTranslator.declinesNames ? cast.givenNames : [:])
        if !names.isEmpty { parts.append(names.summary) }
        if cast.isEmpty, PlaybackPreferences.activeEngine == .offline { parts.append("postavy z TMDB: ne") }
        let info = parts.isEmpty ? "nic nerozpoznáno" : parts.joined(separator: " · ")
        for cue in group { speakerInfo[cue.text] = info }
    }

    /// Postavy a rod herců z TMDB; bez klíče TMDB zůstanou jen oslovení („sir“, „my lady“) a popisky.
    private func loadCast() async {
        guard player.translating, PlaybackPreferences.activeEngine == .offline,
              OfflineTranslator.usesGenderHints || OfflineTranslator.declinesNames, let client = tmdb.client else { return }
        let item = context.item
        let lookup = TMDBClient.imdbID(in: item.id) ?? item.id
        guard let characters = try? await client.characters(id: lookup, type: item.type, name: item.name, year: item.year),
              !characters.isEmpty else { return }
        cast = CastGenders(characters: characters)
    }

    /// Chyba překladu se ukáže jednou (třeba chybějící offline model), ne u každé repliky.
    private func reportTranslationFailure(_ error: Error? = nil) {
        guard !reportedTranslationError else { return }
        reportedTranslationError = true
        if let error = error as? LLMTranslator.LLMError {
            player.subtitleError = error.isTemporary
                ? "\(PlaybackPreferences.activeEngine.name) je teď nedostupný (\(error.localizedDescription)), dočasně překládá Google."
                : "Překlad se nepodařil: \(error.localizedDescription)"
        } else if PlaybackPreferences.activeEngine == .offline, !OfflineModelStore.shared.isInstalled {
            player.subtitleError = OfflineTranslator.TranslatorError.notInstalled.localizedDescription
        } else {
            player.subtitleError = "Část titulků se nepodařilo přeložit, zůstanou v originále."
        }
    }

    private var remaining: Double { player.duration - player.currentTime }

    /// Další díl se hledá s předstihem, aby byl odkaz připravený.
    private var fetchNext: Bool {
        if let creditsStart, player.currentTime >= creditsStart - 60 { return true }
        return player.hasEnded || (player.duration > 60 && remaining <= Double(max(PlaybackPreferences.nextSeconds + 30, 90)))
    }

    /// Tlačítko se ukáže od začátku titulků, jinak podle Nastavení → Přehrávač → Zobrazit další díl.
    private var showNextButton: Bool {
        if let creditsStart, player.currentTime >= creditsStart { return true }
        return player.hasEnded || (player.duration > 60 && remaining <= Double(PlaybackPreferences.nextSeconds))
    }

    /// Začátek závěrečných titulků, je-li známý (jen u dílů seriálu).
    private var creditsStart: Double? {
        guard context.season != nil, player.duration > 60 else { return nil }
        return segments.first { $0.kind == .credits }?.start
    }

    /// Právě běžící úvod, shrnutí nebo upoutávka.
    private var currentSkip: SkipSegment? {
        guard player.isLoaded, player.duration > 0, !player.hasEnded else { return nil }
        return segments.first { $0.kind != .credits && $0.contains(player.currentTime, duration: player.duration) }
    }

    /// Mění se, když přibude nebo se přepne externí soubor titulků.
    private var externalSubtitleKey: String {
        let files = player.tracks.filter { $0.type == "sub" && $0.externalFile != nil }
        return files.map { "\($0.externalFile ?? "")\($0.selected)" }.joined(separator: "|") + "|\(player.duration > 0)"
    }

    /// Hlídat konec dialogů ve vložených titulcích: posledních 15 minut, když začátek titulků ještě není známý.
    private var embeddedCreditsWatch: Bool {
        guard PlaybackPreferences.skipSegments, context.season != nil, player.duration > 600,
              remaining <= 900, !player.hasEnded else { return false }
        guard let track = player.tracks.first(where: { $0.type == "sub" && $0.selected }),
              track.externalFile == nil, track.isTextSubtitle else { return false }
        return !segments.contains { $0.kind == .credits && !$0.isEstimate }
    }

    private var skipDiagnosticsText: String {
        let list = segments.map { "\($0.kind.rawValue) \(Self.clock($0.start))–\($0.end.map(Self.clock) ?? "konec") [\($0.source.rawValue)]" }
        var lines = list.isEmpty ? ["úseky: nic"] : list
        lines.append("díl: \(context.season.map { "S\($0)E\(context.episode ?? 0)" } ?? "film (titulky se nehledají)")")
        lines.append("snímky: " + (visionCreditsWatch ? "běží" : "neběží (posledních 12 min dílu)"))
        if !visionStatus.isEmpty { lines.append(visionStatus) }
        lines.append(sccBase == nil ? "sdílení: zdroj není Stream Cinema" : (shareStatus.isEmpty ? "sdílení: zatím nic" : shareStatus))
        if player.isLoaded { lines.append(player.formatDiagnostics()) }
        return lines.joined(separator: "\n")
    }

    private static func clock(_ seconds: Double) -> String {
        let s = Int(max(seconds, 0))
        let h = s / 3600, m = s / 60 % 60, sec = s % 60
        let two = { (v: Int) in v < 10 ? "0\(v)" : "\(v)" }
        return h > 0 ? "\(h):\(two(m)):\(two(sec))" : "\(s / 60):\(two(sec))"
    }

    /// Snímky se zkoumají v posledních 12 minutách dílu, dokud se začátek titulků nenajde jinak.
    private var visionCreditsWatch: Bool {
        PlaybackPreferences.skipSegments && context.season != nil && player.duration > 600 && remaining <= 720
            && player.isLoaded && !player.hasEnded && !player.isPaused
            && !segments.contains { $0.kind == .credits && !$0.isEstimate }
    }

    /// Každé 4 s snímek obrazu; tři snímky s titulky po sobě = titulky začaly u prvního z nich.
    private func watchVisionCredits() async {
        var run: [Double] = []
        let cache = player.cacheAccess
        let grabber = FrameGrabber { start, end, path in cache.dump(from: start, to: end, path: path) }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(4))
            let time = player.currentTime
            guard let frame = await grabber.frame(near: time), !Task.isCancelled else {
                visionStatus = "snímek se nepodařil (\(Self.clock(time)))"
                continue
            }
            let result = await CreditsDetector.analyze(frame)
            visionStatus = "\(Self.clock(time)): \(result.lines) ř., jas \(Int(result.brightness * 100)) %"
                + (result.isCredits ? " → titulky \(run.count + 1)/3" : "")
            if result.isCredits {
                // Po přetočení se řada počítá znovu.
                if let last = run.last, time - last > 12 || time < last { run = [] }
                run.append(time)
                if run.count >= 3 {
                    let credits = SkipSegment(kind: .credits, start: max(run[0] - 2, 0), end: nil, source: .vision)
                    segments = SkipSegments.merge([segments.filter { !$0.isEstimate }, [credits]])
                    return
                }
            } else {
                run = []
            }
        }
    }

    /// Čte z mezipaměti titulky před přehrávanou pozicí. Když mezipaměť sahá až na konec,
    /// rozhodne konec posledního dialogu; jinak aspoň dlouhé ticho bez titulků v posledních minutách.
    private func watchEmbeddedCredits() async {
        let cache = player.cacheAccess
        let reader = SubtitleCacheReader { start, end, path in cache.dump(from: start, to: end, path: path) }
        var cues: [SubtitleCue] = []
        var readUntil = max(player.time, player.duration - 900)
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(10))
            let duration = player.duration
            guard let cacheEnd = cache.cacheEnd(), cacheEnd - readUntil >= 10 else { continue }
            guard let found = await reader.cues(from: max(readUntil - 1, player.time), to: cacheEnd - 0.5),
                  !Task.isCancelled else { continue }
            readUntil = cacheEnd - 0.5
            let known = cues
            cues.append(contentsOf: found.filter { cue in !known.contains { $0.text == cue.text && abs($0.start - cue.start) < 1 } })
            var credits = cacheEnd >= duration - 2
                ? SkipSegments.creditsFromSubtitles(cues, duration: duration) : nil
            if credits == nil, let last = cues.max(by: { $0.end < $1.end }),
               cacheEnd - last.end >= 60, duration - last.end <= min(600, duration * 0.15) {
                credits = SkipSegment(kind: .credits, start: last.end + 2, end: nil, source: .subtitles)
            }
            if let credits {
                segments = SkipSegments.merge([segments.filter { !$0.isEstimate }, [credits]])
                return
            }
        }
    }

    private func loadSegments() async {
        let fromChapters = SkipSegments.fromChapters(player.chapters(), duration: player.duration)
        segments = SkipSegments.merge([fromChapters, learnedCredits])
        let item = context.item
        guard item.type != WebDAVFile.type else { return }
        let imdb = TMDBClient.imdbID(in: item.id) ?? TMDBClient.imdbID(in: context.videoID)
        let tmdb = item.id.hasPrefix("tmdb:") ? Int(item.id.dropFirst(5).split(separator: ":").first ?? "") : nil
        let base = sccBase, videoID = context.videoID, duration = player.duration
        async let scc: [SkipSegment] = base == nil ? [] : SkipSegments.fromSCC(base: base!, id: videoID, duration: duration)
        let fromDB = await SkipSegments.fromDatabases(imdb: imdb, tmdb: tmdb, season: context.season, episode: context.episode,
                                                      isMovie: context.season == nil, duration: player.duration)
        let fromSCC = await scc
        if Task.isCancelled { return }
        sccKinds = Set(fromSCC.filter { !$0.isEstimate }.map(\.kind))
        // Přednost: kapitoly, časy tohoto dílu ze Stream Cinema, databáze, titulky, odhady z ostatních dílů.
        segments = SkipSegments.merge([fromChapters, fromSCC.filter { !$0.isEstimate }, fromDB,
                                       segments.filter { $0.source == .subtitles || $0.source == .vision },
                                       fromSCC.filter(\.isEstimate), learnedCredits])
    }

    private var isTorrent: Bool { playback.url.scheme == TorBox.scheme }

    /// Připravovat snímek pro PiP: hraje se přes Metal a okno se má otevřít při odchodu na plochu.
    private var pipFramesWatch: Bool {
        PlaybackPreferences.autoPiP && PiPController.isSupported && player.isLoaded && !player.isPaused
            && !player.pip.isActive && !player.pip.inlineMode && scenePhase == .active
    }

    /// Zavření přehrávače: nejdřív otočit displej na výšku, teprve pak zavřít,
    /// jinak se obrazovky pod přehrávačem na chvíli vykreslí na šířku.
    private func close() {
        let landscape = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.effectiveGeometry.interfaceOrientation }
            .contains { $0.isLandscape }
        OrientationLock.set(.portrait)
        guard landscape else { return finishClose() }
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            finishClose()
        }
    }

    private func finishClose() {
        if let closePlayer { closePlayer() } else { dismiss() }
    }

    /// Přechody aplikace (plocha, návrat, ovládací centrum).
    private func handleScenePhase() {
        switch scenePhase {
        case .inactive:
            // Začátek odchodu na plochu: kreslení do paměti hned, okno PiP pak začne živým videem.
            if PlaybackPreferences.autoPiP, PiPController.isSupported, player.isLoaded, !player.hasEnded {
                player.pip.preSwitch()
            }
        case .background:
            saveProgress()
            if let translationKey { TranslationCache.save(translationKey, translated) }
            // Během obrazu v obraze hraje druhý přehrávač, hlavní už stojí.
            guard !player.pip.isActive else { break }
            // Okno PiP při odchodu na plochu otevírá systém sám (jako v iOS-SCC): zatím jen
            // vypnout obraz (Metal na pozadí kreslit nesmí) a hrát dál. Když okno do pár
            // sekund nenaskočí, přehrávání se zastaví jako dřív.
            if PlaybackPreferences.autoPiP, PiPController.isSupported, player.isLoaded, !player.isPaused, !player.hasEnded {
                // Kreslení do paměti smí na pozadí běžet dál; Metal ne.
                if !player.pip.inlineMode && !player.pip.preSwitched { player.setVideoEnabled(false) }
                backgroundFallback?.cancel()
                let state = player.pip.debugState
                backgroundFallback = Task {
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled, !player.pip.isActive, scenePhase == .background else { return }
                    if PlaybackPreferences.skipDiagnostics {
                        player.pip.message = "Okno PiP se samo neotevřelo (\(state))."
                    }
                    player.pause()
                    player.setVideoEnabled(false)
                    player.enterBackground()
                }
                break
            }
            player.pause()
            player.setVideoEnabled(false)
            // Po chvíli zavře soubor, aby hosting nepočítal visící stahování.
            player.enterBackground()
        case .active:
            backgroundFallback?.cancel()
            backgroundFallback = nil
            // Okno se neotevřelo (ovládací centrum, přepínač aplikací…): zpátky na Metal.
            player.pip.cancelPreSwitch()
            player.enterForeground()
            if !player.pip.isActive { player.setVideoEnabled(true) }
        default:
            break
        }
    }

    /// Stav vestavěného torrentového klienta během načítání.
    private func watchTorrentStatus() async {
        guard isTorrent, TorrentEngine.source == .builtIn, let hash = playback.url.host() else { return }
        while !Task.isCancelled {
            // Pojistka: VPN spadla → stahování se hned zastaví.
            if TorrentEngine.vpnOnly && !TorrentEngine.isVPNActive {
                player.pause()
                TorrentEngine.stopAll()
                player.error = TorrentEngine.vpnMessage
                return
            }
            if let status = TorrentEngine.status(hash: hash) {
                let peers = status.peers ?? 0
                let mb = Int(Double(status.bytes ?? 0) / 1_048_576)
                torrentStatus = status.state == "metadata"
                    ? "Torrent: hledám peery (\(peers))…"
                    : "Torrent: peerů \(peers), staženo \(mb) MB"
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// Pošle do Stream Cinema jen to, co tam pro tuto verzi videa ještě není
    /// (čte se, co doplnil první, kdo díl pustil). Čeká na odpověď serveru.
    private func shareSegments(_ list: [SkipSegment]) {
        guard let base = sccBase, let known = sccKinds, player.duration > 0 else { return }
        let id = context.videoID, duration = player.duration
        for segment in list where segment.isShareable && !known.contains(segment.kind) {
            let key = segment.kind.rawValue
            guard !reported.contains(key) else { continue }
            reported.insert(key)
            Task {
                let status = await SkipSegments.report(segment, base: base, id: id, duration: duration)
                shareStatus = "odesláno \(segment.kind.rawValue): \(status == 200 ? "OK" : "chyba \(status)")"
            }
        }
        if list.allSatisfy({ !$0.isShareable || known.contains($0.kind) }), shareStatus.isEmpty, !known.isEmpty {
            shareStatus = "sdílení: časy už v databázi jsou (\(known.map(\.rawValue).sorted().joined(separator: ", ")))"
        }
    }

    /// Stream Cinema (`…/stremio/<klíč>`), ze kterého zdroj pochází – tam se časy sdílejí.
    private var sccBase: String? { SkipSegments.sccBase(from: playback.addonBase) }

    /// Začátek titulků podle předchozích dílů seriálu (nejslabší zdroj, jen když nic jiného není).
    private var learnedCredits: [SkipSegment] {
        guard context.season != nil, player.duration > 600,
              let beforeEnd = SkipSegments.Learned.beforeEnd(series: context.item.id) else { return [] }
        return [SkipSegment(kind: .credits, start: player.duration - beforeEnd, end: nil, source: .learned)]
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
                Button("Zavřít", systemImage: "xmark") { close() }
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
                Button("Diagnostika", systemImage: showsSkipDiagnostics ? "waveform.path.ecg.rectangle.fill" : "waveform.path.ecg.rectangle") {
                    showsSkipDiagnostics.toggle()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
                if PiPController.isSupported && player.isLoaded {
                    Button("Obraz v obraze", systemImage: "pip.enter") { player.startPiP() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.glass)
                }
                TrackMenus(player: player, subtitles: subtitles,
                           openSubtitlesAvailable: OpenSubtitlesSettings.isConfigured && context.item.type != WebDAVFile.type,
                           openSubtitles: openSubtitles.filter { openVerdicts[$0.fileID] != false },
                           hiddenOpenSubtitles: openSubtitles.filter { openVerdicts[$0.fileID] == false }.count,
                           verified: Set(openVerdicts.filter(\.value).keys),
                           preferredLanguage: OpenSubtitlesSettings.language,
                           searching: searchingOpenSubtitles,
                           onSearch: { Task { await searchOpenSubtitles(auto: false) } },
                           onPick: { subtitle in Task { await loadOpenSubtitle(subtitle) } },
                           showingSubtitles: $subtitlePanel, showingAudio: $audioPanel, showingSpeed: $speedPanel)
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

    // MARK: OpenSubtitles

    /// Stopa je v daném jazyce (mpv hlásí cs, cze, eng…).
    private func track(_ track: Track, isIn code: String) -> Bool {
        guard let lang = track.lang?.lowercased() else { return false }
        return (PlaybackPreferences.language(code)?.aliases ?? [code]).contains(lang) || lang.hasPrefix(code + "-")
    }

    /// Vybrané titulky jsou už v jazyce, do kterého se překládá.
    private var selectedSubtitleInTarget: Bool {
        guard let target = PlaybackPreferences.activeTarget,
              let selected = player.tracks.first(where: { $0.type == "sub" && $0.selected }) else { return false }
        return track(selected, isIn: target)
    }

    /// - `auto`: po spuštění; vybere titulky, které sedí na délku videa, a když v jazyce chybí,
    ///   anglické k překladu offline modelem. Ručně (z nabídky) jen vypíše, co našel.
    private func searchOpenSubtitles(auto: Bool) async {
        guard context.item.type != WebDAVFile.type else { return }
        let language = OpenSubtitlesSettings.language
        let subs = player.tracks.filter { $0.type == "sub" }
        // Titulky v jazyce už ve videu jsou: nic se nestahuje.
        if auto, subs.contains(where: { track($0, isIn: language) }) { return }
        let fallback = OpenSubtitlesSettings.translatesFallback && player.translating
        let englishTrack = subs.first { track($0, isIn: "en") && $0.isTextSubtitle }
        searchingOpenSubtitles = true
        defer { searchingOpenSubtitles = false }
        if !auto {
            let languages = language == "en" ? ["en"] : [language, "en"]
            let hash = OpenSubtitlesSettings.usesHash ? await OpenSubtitles.hash(playURL ?? playback.url, headers: playback.headers) : nil
            do {
                openSubtitles = try await OpenSubtitles.shared.search(id: context.videoID, type: context.item.type,
                                                                      season: context.season, episode: context.episode,
                                                                      languages: languages, hash: hash)
                    .sorted { OpenSubtitles.score($0, name: releaseName) > OpenSubtitles.score($1, name: releaseName) }
                openVerdicts = await OpenSubtitles.shared.verdicts(openSubtitles, for: context.videoID, duration: player.duration)
                if openSubtitles.isEmpty {
                    player.subtitleError = "OpenSubtitles k tomuto videu nic nenašel"
                        + OpenSubtitles.describe(id: context.videoID, season: context.season, episode: context.episode) + "."
                }
            } catch {
                player.subtitleError = error.localizedDescription
            }
            return
        }
        // Anglické ve videu stačí k překladu, ze serveru se stahují jen při jejich chybění.
        var languages = [language]
        if fallback, englishTrack == nil, language != "en" { languages.append("en") }
        let result = await OpenSubtitles.shared.autoPick(id: context.videoID, type: context.item.type,
                                                         season: context.season, episode: context.episode,
                                                         video: playURL ?? playback.url, headers: playback.headers,
                                                         release: playback.releaseName,
                                                         duration: player.duration, languages: languages)
        guard !Task.isCancelled else { return }
        openSubtitles = result.candidates
            .sorted { OpenSubtitles.score($0, name: releaseName) > OpenSubtitles.score($1, name: releaseName) }
        openVerdicts = await OpenSubtitles.shared.verdicts(openSubtitles, for: context.videoID, duration: player.duration)
        if let pick = result.pick {
            player.addSubtitleFile(pick.file, title: "OpenSubtitles · \(pick.subtitle.languageName)",
                                   lang: pick.subtitle.language)
        } else if fallback, let englishTrack, !subs.contains(where: \.selected) {
            player.selectSubtitle(englishTrack.id)
        } else if let message = result.message, !subs.contains(where: \.selected) {
            player.subtitleError = message
        }
    }

    /// Název souboru a zdroje pro porovnání s názvy vydání titulků.
    private var releaseName: String { OpenSubtitles.releaseName(playURL ?? playback.url) + " " + playback.releaseName }

    private func loadOpenSubtitle(_ subtitle: OpenSubtitles.Subtitle) async {
        do {
            let file = try await OpenSubtitles.shared.download(subtitle, for: context.videoID)
            // Nesedící titulky se nezapnou a ze seznamu zmizí.
            let fits = OpenSubtitles.fits(file, duration: player.duration)
            openVerdicts[subtitle.fileID] = fits
            guard fits else {
                player.subtitleError = "Titulky „\(subtitle.release)“ nesedí na délku videa (jiný střih nebo verze), vyber jiné."
                return
            }
            player.addSubtitleFile(file, title: "OpenSubtitles · \(subtitle.languageName)", lang: subtitle.language)
            await OpenSubtitles.shared.remember(subtitle, file: file, for: context.videoID)
        } catch {
            player.subtitleError = error.localizedDescription
        }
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
    var openSubtitlesAvailable = false
    var openSubtitles: [OpenSubtitles.Subtitle] = []
    var hiddenOpenSubtitles = 0
    var verified: Set<Int> = []
    var preferredLanguage = "cs"
    var searching = false
    var onSearch: () -> Void = {}
    var onPick: (OpenSubtitles.Subtitle) -> Void = { _ in }

    /// Otevřený panel titulků (řídí ho přehrávač, aby se mezitím neschovalo ovládání).
    @Binding var showingSubtitles: Bool
    @Binding var showingAudio: Bool
    @Binding var showingSpeed: Bool

    private var openLanguages: [String] {
        var seen = Set<String>()
        return openSubtitles.map(\.language).filter { seen.insert($0).inserted }
            .sorted { ($0 == preferredLanguage ? 0 : 1, $0) < ($1 == preferredLanguage ? 0 : 1, $1) }
    }

    var body: some View {
        HStack {
            Button { showingAudio = true } label: {
                Image(systemName: "waveform").frame(width: 28, height: 28)
            }
            .accessibilityLabel("Zvuk")
            .popover(isPresented: $showingAudio, arrowEdge: .top) {
                AudioPanel(player: player) { showingAudio = false }
                    .presentationCompactAdaptation(.popover)
            }

            // Vlastní panel místo systémové nabídky: ta se po otevření neaktualizuje (výsledky hledání)
            // a při překreslování přehrávače nejde posouvat.
            Button { showingSubtitles = true } label: {
                Image(systemName: "captions.bubble").frame(width: 28, height: 28)
            }
            .accessibilityLabel("Titulky")
            .popover(isPresented: $showingSubtitles, arrowEdge: .top) {
                SubtitlePanel(player: player, subtitles: subtitles, openSubtitlesAvailable: openSubtitlesAvailable,
                              openSubtitles: openSubtitles, hiddenOpenSubtitles: hiddenOpenSubtitles,
                              verified: verified, languages: openLanguages, searching: searching,
                              onSearch: onSearch,
                              onPick: { subtitle in
                                  showingSubtitles = false
                                  onPick(subtitle)
                              },
                              close: { showingSubtitles = false })
                    .presentationCompactAdaptation(.popover)
            }

            Button { showingSpeed = true } label: {
                Image(systemName: "speedometer").frame(width: 28, height: 28)
            }
            .accessibilityLabel("Rychlost")
            .popover(isPresented: $showingSpeed, arrowEdge: .top) {
                SpeedPanel(player: player) { showingSpeed = false }
                    .presentationCompactAdaptation(.popover)
            }
        }
        .buttonStyle(.glass)
    }


    private func item(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }
}

/// Panel titulků ve vzhledu systémové nabídky: sekce s nadpisy, zaškrtnutí, ikony vpravo.
private struct SubtitlePanel: View {
    let player: MPVPlayer
    let subtitles: [SubtitleItem]
    let openSubtitlesAvailable: Bool
    let openSubtitles: [OpenSubtitles.Subtitle]
    let hiddenOpenSubtitles: Int
    let verified: Set<Int>
    let languages: [String]
    let searching: Bool
    let onSearch: () -> Void
    let onPick: (OpenSubtitles.Subtitle) -> Void
    let close: () -> Void

    var body: some View {
        let embedded = player.tracks.filter { $0.type == "sub" }
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                panelHeader("Titulky")
                panelRow("Vypnuto", selected: !embedded.contains(where: \.selected)) {
                    player.selectSubtitle(nil)
                    close()
                }
                ForEach(embedded) { track in
                    // „Czech · Čeština[Forced] · subrip“ → jazyk nahoře, zbytek menším písmem.
                    let parts = track.label.components(separatedBy: " · ")
                    panelRow(parts.first ?? track.label, detail: parts.dropFirst().joined(separator: " · "),
                        selected: track.selected) {
                        player.selectSubtitle(track.id)
                        close()
                    }
                }
                if !subtitles.isEmpty {
                    panelSeparator
                    panelHeader("Z doplňků")
                    ForEach(Array(subtitles.enumerated()), id: \.offset) { index, subtitle in
                        panelRow("\(subtitle.languageName) (\(index + 1))", icon: "puzzlepiece.extension") {
                            close()
                            Task { await player.addSubtitle(subtitle) }
                        }
                    }
                }
                if openSubtitlesAvailable {
                    panelSeparator
                    panelHeader("OpenSubtitles")
                    panelRow(searching ? "Hledám…" : openSubtitles.isEmpty ? "Hledat titulky" : "Hledat znovu",
                        icon: searching ? nil : "magnifyingglass", progress: searching, action: onSearch)
                        .disabled(searching)
                    if hiddenOpenSubtitles > 0 {
                        Text("Nesedí na délku videa: \(hiddenOpenSubtitles) (skryté)")
                            .font(.footnote).foregroundStyle(.secondary)
                            .padding(.horizontal, 16).padding(.bottom, 8)
                    }
                    ForEach(languages, id: \.self) { language in
                        panelSeparator
                        panelHeader(Locale.current.localizedString(forLanguageCode: language)?.capitalized ?? language)
                        ForEach(openSubtitles.filter { $0.language == language }.prefix(25)) { subtitle in
                            panelRow(subtitle.release.isEmpty ? "Bez názvu" : subtitle.release, detail: notes(subtitle),
                                icon: verified.contains(subtitle.fileID) || subtitle.hashMatch ? "checkmark.seal.fill"
                                    : subtitle.machineTranslated ? "cpu" : "captions.bubble",
                                tint: verified.contains(subtitle.fileID) || subtitle.hashMatch ? .green : nil) {
                                onPick(subtitle)
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 6)
        }
        .scrollIndicators(.visible)
        .frame(width: 330)
        .frame(maxHeight: panelMaxHeight)
        .fixedSize(horizontal: false, vertical: true)
    }





    private func notes(_ subtitle: OpenSubtitles.Subtitle) -> String {
        [verified.contains(subtitle.fileID) ? "sedí na délku" : subtitle.hashMatch ? "sedí na soubor" : nil,
         "\(subtitle.downloads.formatted(.number.notation(.compactName))) stažení",
         subtitle.hearingImpaired ? "pro neslyšící" : nil,
         subtitle.machineTranslated ? "strojový překlad" : nil].compactMap { $0 }.joined(separator: " · ")
    }
}


/// Zvukové stopy: jazyk nahoře, kodek a kanály pod ním.
private struct AudioPanel: View {
    let player: MPVPlayer
    let close: () -> Void

    var body: some View {
        let tracks = player.tracks.filter { $0.type == "audio" }
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                panelHeader("Zvuk")
                if tracks.isEmpty {
                    Text("Žádné zvukové stopy").font(.body).foregroundStyle(.secondary)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                }
                ForEach(tracks) { track in
                    let parts = track.label.components(separatedBy: " · ")
                    panelRow(parts.first ?? track.label, detail: parts.dropFirst().joined(separator: " · "),
                             selected: track.selected) {
                        player.selectAudio(track.id)
                        close()
                    }
                }
            }
            .padding(.vertical, 6)
        }
        .scrollIndicators(.visible)
        .frame(width: 300)
        .frame(maxHeight: panelMaxHeight)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Rychlost přehrávání.
private struct SpeedPanel: View {
    let player: MPVPlayer
    let close: () -> Void
    private let speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                panelHeader("Rychlost")
                ForEach(speeds, id: \.self) { speed in
                    panelRow(speed == 1 ? "Normální" : "\(speed.formatted())×",
                             detail: speed == 1 ? "1×" : "",
                             selected: abs(player.speed - speed) < 0.01) {
                        player.setSpeed(speed)
                        close()
                    }
                }
            }
            .padding(.vertical, 6)
        }
        .scrollIndicators(.visible)
        .frame(width: 240)
        .frame(maxHeight: panelMaxHeight)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Panely přehrávače (titulky, zvuk, rychlost) ve vzhledu systémové nabídky
// Sdílí je i přehrávač AetherEngine (AetherPlayerView.swift).

/// Panel se musí vejít pod tlačítko celý, jinak iOS ořízne první a poslední položku
/// (na šířku je displej nízký).
@MainActor
var panelMaxHeight: CGFloat {
    let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen.bounds.height }.first ?? 700
    return max(min(520, screen - 150), 200)
}

func panelHeader(_ title: String) -> some View {
    Text(title)
        .font(.footnote.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 4)
}

var panelSeparator: some View {
    Rectangle().fill(.white.opacity(0.1)).frame(height: 1).padding(.horizontal, 14).padding(.vertical, 6)
}

@MainActor
func panelRow(_ title: String, detail: String = "", selected: Bool = false, icon: String? = nil,
                 tint: Color? = nil, progress: Bool = false, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        HStack(spacing: 10) {
            Image(systemName: "checkmark")
                .font(.body.weight(.semibold))
                .opacity(selected ? 1 : 0)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body).lineLimit(2).multilineTextAlignment(.leading)
                if !detail.isEmpty {
                    Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            if progress {
                ProgressView()
            } else if let icon {
                Image(systemName: icon).foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
}

/// Přeložené titulky kreslené aplikací (vlastní titulky mpv jsou při překladu schované).
enum SpeakerDiagnostics {
    static let key = "speakerDiagnostics"
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: key) }
}

private struct TranslatedSubtitle: View {
    /// Posuny černých kopií textu, ze kterých je obrys (1,5 bodu do všech stran).
    static let outline: [CGSize] = (0..<12).map { i in
        let angle = Double(i) / 12 * 2 * .pi
        return CGSize(width: cos(angle) * 1.5, height: sin(angle) * 1.5)
    }
    let text: String
    let raised: Bool
    var original: String? = nil
    var detail: String? = nil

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
                    .fixedSize(horizontal: false, vertical: true)
                    .shadow(color: .black, radius: background ? 0 : 1)
                    .padding(.horizontal, background ? 8 : 0)
                    .padding(.vertical, background ? 2 : 0)
                    .background(background ? Color.black.opacity(0.6) : .clear, in: .rect(cornerRadius: 5))
            }
            if let detail {
                Text(detail)
                    .font(.caption.monospaced())
                    .foregroundStyle(.yellow)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.7), in: .rect(cornerRadius: 4))
            }
        }
        .padding(.horizontal, 40)
        .padding(.bottom, raised ? 90 : 24 + CGFloat(100 - PlaybackPreferences.subtitlePosition) * 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(.easeOut(duration: 0.2), value: raised)
    }

    private func subtitle(background: Bool) -> some View {
        let font = Font.system(size: 20 * PlaybackPreferences.subtitleSize,
                               weight: PlaybackPreferences.subtitleBold ? .semibold : .regular)
        // Ostrý černý obrys (jako mpv) místo rozmazaného stínu: stín se kreslí mimo obrazovku
        // a nad HDR videem text i obraz kolem něj zmatňoval.
        return ZStack {
            if !background {
                ForEach(Self.outline.indices, id: \.self) { i in
                    Text(text).font(font).multilineTextAlignment(.center)
                        .foregroundStyle(.black)
                        .offset(x: Self.outline[i].width, y: Self.outline[i].height)
                }
            }
            Text(text).font(font).multilineTextAlignment(.center)
                .foregroundStyle(PlaybackPreferences.color(PlaybackPreferences.subtitleColor))
        }
        .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, background ? 10 : 0)
            .padding(.vertical, background ? 4 : 0)
            .background(background ? Color.black.opacity(0.6) : .clear, in: .rect(cornerRadius: 6))
    }
}
