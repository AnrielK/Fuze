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
    /// Nalezené titulky z OpenSubtitles (nabídka titulků) a zda se právě hledá.
    @State private var openSubtitles: [OpenSubtitles.Subtitle] = []
    @State private var searchingOpenSubtitles = false
    @State private var showingOpenSubtitles = false
    @State private var showControls = true
    @State private var interaction = 0
    @State private var scrub: Double?
    @State private var next: Playback?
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

            if let next, showNextButton {
                Button("Další díl", systemImage: "forward.end.fill") { onNext(next) }
                    .buttonStyle(.glassProminent)
                    .padding(.trailing)
                    .padding(.bottom, 64)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
        // Seznam titulků z OpenSubtitles jako okno: dá se posouvat a je rozdělený podle jazyka.
        .sheet(isPresented: $showingOpenSubtitles) {
            OpenSubtitlesSheet(results: openSubtitles, searching: searchingOpenSubtitles,
                               preferred: OpenSubtitlesSettings.language,
                               onSearch: { Task { await searchOpenSubtitles(auto: false) } },
                               onPick: { subtitle in
                                   showingOpenSubtitles = false
                                   Task { await loadOpenSubtitle(subtitle) }
                               })
                .presentationDetents([.medium, .large])
                .presentationBackground(.ultraThinMaterial)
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
        // OpenSubtitles: až je známá délka videa (podle ní se ověří, že titulky sedí).
        .task(id: player.duration > 0) {
            guard player.duration > 0, OpenSubtitlesSettings.autoSearch else { return }
            await searchOpenSubtitles(auto: true)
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
                // Po chvíli zavře soubor, aby hosting nepočítal visící stahování.
                player.enterBackground()
            case .active:
                player.enterForeground()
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
                TrackMenus(player: player, subtitles: subtitles, openSubtitles: openSubtitles,
                           openSubtitlesAvailable: OpenSubtitlesSettings.isConfigured && context.item.type != WebDAVFile.type,
                           onOpenSubtitles: {
                               showingOpenSubtitles = true
                               if openSubtitles.isEmpty { Task { await searchOpenSubtitles(auto: false) } }
                           })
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
            let hash = OpenSubtitlesSettings.usesHash ? await OpenSubtitles.hash(playback.url, headers: playback.headers) : nil
            do {
                openSubtitles = try await OpenSubtitles.shared.search(id: context.videoID, type: context.item.type,
                                                                      season: context.season, episode: context.episode,
                                                                      languages: languages, hash: hash)
                    .sorted { OpenSubtitles.score($0, name: OpenSubtitles.releaseName(playback.url))
                        > OpenSubtitles.score($1, name: OpenSubtitles.releaseName(playback.url)) }
                if openSubtitles.isEmpty { player.subtitleError = "OpenSubtitles k tomuto videu nic nenašel." }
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
                                                         video: playback.url, headers: playback.headers,
                                                         duration: player.duration, languages: languages)
        guard !Task.isCancelled else { return }
        openSubtitles = result.candidates
        if let pick = result.pick {
            player.addSubtitleFile(pick.file, title: "OpenSubtitles · \(pick.subtitle.languageName)",
                                   lang: pick.subtitle.language)
        } else if fallback, let englishTrack, !subs.contains(where: \.selected) {
            player.selectSubtitle(englishTrack.id)
        } else if let message = result.message, !subs.contains(where: \.selected) {
            player.subtitleError = message
        }
    }

    private func loadOpenSubtitle(_ subtitle: OpenSubtitles.Subtitle) async {
        do {
            let file = try await OpenSubtitles.shared.download(subtitle, for: context.videoID)
            player.addSubtitleFile(file, title: "OpenSubtitles · \(subtitle.languageName)", lang: subtitle.language)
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
    var onOpenSubtitles: () -> Void = {}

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
                if openSubtitlesAvailable {
                    Button("OpenSubtitles…", systemImage: "magnifyingglass", action: onOpenSubtitles)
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

/// Titulky z OpenSubtitles po jazycích (nejdřív požadovaný), nejlepší shoda nahoře.
private struct OpenSubtitlesSheet: View {
    let results: [OpenSubtitles.Subtitle]
    let searching: Bool
    let preferred: String
    let onSearch: () -> Void
    let onPick: (OpenSubtitles.Subtitle) -> Void
    @Environment(\.dismiss) private var dismiss

    private var languages: [String] {
        var seen = Set<String>()
        let list = results.map(\.language).filter { seen.insert($0).inserted }
        return list.sorted { ($0 == preferred ? 0 : 1, $0) < ($1 == preferred ? 0 : 1, $1) }
    }

    var body: some View {
        NavigationStack {
            List {
                if results.isEmpty {
                    if searching {
                        HStack { ProgressView(); Text("Hledám…").foregroundStyle(.secondary) }
                    } else {
                        Text("Nic nenalezeno.").foregroundStyle(.secondary)
                    }
                }
                if !results.isEmpty, !results.contains(where: { $0.language == preferred }) {
                    Text("V jazyce \(Locale.current.localizedString(forLanguageCode: preferred) ?? preferred) nic není.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(languages, id: \.self) { language in
                    Section(Locale.current.localizedString(forLanguageCode: language)?.capitalized ?? language) {
                        ForEach(results.filter { $0.language == language }) { subtitle in
                            Button { onPick(subtitle) } label: { row(subtitle) }
                                .foregroundStyle(.primary)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .navigationTitle("OpenSubtitles")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Zavřít", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Hledat znovu", systemImage: "arrow.clockwise", action: onSearch).disabled(searching)
                }
            }
        }
    }

    private func row(_ subtitle: OpenSubtitles.Subtitle) -> some View {
        HStack(alignment: .top, spacing: 12) {
            // Odznak: titulky jsou k přesně tomuto souboru (shoda otisku).
            Image(systemName: subtitle.hashMatch ? "checkmark.seal.fill" : subtitle.machineTranslated ? "cpu" : "captions.bubble")
                .foregroundStyle(subtitle.hashMatch ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(subtitle.release.isEmpty ? "Bez názvu" : subtitle.release)
                    .font(.subheadline).lineLimit(3)
                let notes = [subtitle.hashMatch ? "sedí na soubor" : nil,
                             "\(subtitle.downloads.formatted(.number.notation(.compactName))) stažení",
                             subtitle.hearingImpaired ? "pro neslyšící" : nil,
                             subtitle.machineTranslated ? "strojový překlad" : nil].compactMap { $0 }
                Text(notes.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Přeložené titulky kreslené aplikací (vlastní titulky mpv jsou při překladu schované).
enum SpeakerDiagnostics {
    static let key = "speakerDiagnostics"
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: key) }
}

private struct TranslatedSubtitle: View {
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
                    .shadow(color: .black, radius: background ? 0 : 2)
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
