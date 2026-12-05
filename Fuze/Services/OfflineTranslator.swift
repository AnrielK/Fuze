import Accelerate
import CoreML
import Foundation

/// Offline překlad MarianMT přes Core ML: tokenizace SentencePiece, kodér, beam search dekodérem.
///
/// Balíček formátu 3 má dekodér s KV cache: každý krok zpracuje jen nový token a vrátí rovnou
/// K nejlepších log-pravděpodobností. Starší balíček (formát 2) přepočítává celou sekvenci
/// v každém kroku; pořád funguje, jen pomaleji.
actor OfflineTranslator {
    static let shared = OfflineTranslator()

    /// Na čem model běží (Nastavení → Offline model → Rychlost).
    enum Units: String, CaseIterable, Identifiable, Sendable {
        case all, neuralEngine, gpu, cpu
        var id: String { rawValue }

        var name: String {
            switch self {
            case .all: "Automaticky"
            case .neuralEngine: "Neural Engine"
            case .gpu: "GPU"
            case .cpu: "Jen CPU"
            }
        }

        var computeUnits: MLComputeUnits {
            switch self {
            case .all: .all
            case .neuralEngine: .cpuAndNeuralEngine
            case .gpu: .cpuAndGPU
            case .cpu: .cpuOnly
            }
        }

        static let key = "offlineComputeUnits"
        static var preferred: Units { Units(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .all }
    }

    /// Navazovat na předchozí repliku (Nastavení → Offline model). Model pak drží číslo, rod a oslovení
    /// mezi větami („Hectore, Parisi, pojďte.“ → „Napijte se se mnou.“), překlad trvá asi o polovinu déle.
    static let contextKey = "offlineContext"
    static var usesContext: Bool { UserDefaults.standard.object(forKey: contextKey) as? Bool ?? true }

    /// Nápověda rodu mluvčího a oslovovaného (Nastavení → Offline model).
    static let genderKey = "offlineGenderHints"
    static var usesGenderHints: Bool { UserDefaults.standard.object(forKey: genderKey) as? Bool ?? true }

    /// Skloňování jmen postav přes zástupná jména (NameDeclension).
    static let namesKey = "offlineNameDeclension"
    static var declinesNames: Bool { UserDefaults.standard.object(forKey: namesKey) as? Bool ?? true }

    /// Oslovení (Nastavení → Offline model): 0 podle scény, -1 raději tykat, 1 raději vykat.
    static let formalityKey = "offlineFormality"
    static var formalityPreference: Int { UserDefaults.standard.integer(forKey: formalityKey) }

    enum TranslatorError: LocalizedError {
        case notInstalled, badOutput
        var errorDescription: String? {
            switch self {
            case .notInstalled: "Offline model není stažený (Nastavení → Titulky → Jazyk a překlad titulků)."
            case .badOutput: "Offline model vrátil neočekávaný výstup."
            }
        }
    }

    private struct Config: Decodable {
        let pieces: [[PieceValue]]
        let vocab: [String: Int]
        let pad: Int
        let eos: Int
        let unk: Int
        let srcLength: Int
        let decLength: Int
        /// Značky cílového jazyka u vícejazyčných modelů („cs“ → id >>ces<<).
        let targets: [String: Int]?
        /// Oddělený slovník cílového jazyka (tc-big).
        let targetVocab: [String: Int]?
        /// Model dotrénovaný na značky rodu a oslovení: „spk_f“ → id <spk_f> (scripts/train_tagged.py).
        let tags: [String: Int]?
    }

    /// Prvek pole `[kus, skóre]`.
    private enum PieceValue: Decodable {
        case text(String)
        case number(Double)

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(Double.self) { self = .number(value) } else {
                self = .text(try container.decode(String.self))
            }
        }
    }

    private var encoder: MLModel?
    private var decoder: MLModel?
    private var tokenizer: SentencePiece?
    private var loadedUnits: Units?
    private var pad = 0, eos = 0, srcLength = 64, decLength = 96
    private var targets: [String: Int] = [:]
    /// Id značek rodu a oslovení (jen dotrénovaný model) a značky právě překládané repliky.
    private var tagIDs: [String: Int] = [:]
    private var activeTags: [Int] = []
    var supportsTags: Bool { !tagIDs.isEmpty }
    /// Formát 3: dekodér s KV cache.
    private var usesCache = false
    /// Kolik paprsků zpracuje dekodér naráz.
    private var batch = 1
    private let beamWidth = 4
    private var cache: [String: Translation] = [:]
    /// Tykání (-) nebo vykání (+) v aktuální scéně, zvlášť pro každý proud replik.
    private var scenes: [String: Int] = [:]
    /// Předchozí replika každého proudu: zdroj a tokeny jejího překladu.
    private var contexts: [String: Context] = [:]
    /// Kolik dalších replik ve scéně ještě oslovuje skupinu („Princes of Troy, …“ → „… vás zdravíme“).
    private var groupLines: [String: Int] = [:]
    /// Přeložené věty-nápovědy rodu („I am a woman.“ → tokeny „Jsem žena.“).
    private var primes: [String: [Int]] = [:]

    private struct Translation {
        let text: String
        let tokens: [Int]
    }

    private struct Context {
        let source: String
        let tokens: [Int]
        /// Kdo repliku řekl (je-li jisté); jiný mluvčí = kontext by přenesl jeho rod.
        var speaker: Gender? = nil
    }

    private struct Candidate {
        let text: String
        let score: Double
        let tokens: [Int]
    }

    // MARK: Veřejné rozhraní

    /// Jazyky, do kterých model umí překládat.
    func supportedTargets() throws -> [String] {
        try load()
        return targets.isEmpty ? ["cs"] : targets.keys.sorted()
    }

    func unload() {
        Task { await HyMTTranslator.shared.unload() }
        encoder = nil
        decoder = nil
        tokenizer = nil
        loadedUnits = nil
        cache = [:]
        primes = [:]
    }

    /// Zapomene přeložené repliky v paměti (po smazání uložených překladů).
    func clearCache() {
        cache = [:]
        contexts = [:]
    }

    /// Načte model a jednou ho spustí, aby první replika ve filmu nečekala na načtení a kompilaci.
    func prewarm() async {
        if HyMT.isSelected {
            await HyMTTranslator.shared.prewarm()
            return
        }
        guard Self.isInstalled else { return }
        await acquire(urgent: false)
        defer { release() }
        do {
            try load()
            _ = try await candidates(for: "Hello.", language: "cs", context: nil)
        } catch {}
    }

    /// Přeloží repliku. Z několika variant (beam search) vybere tu, která drží v dané scéně
    /// stejné oslovení (tykání/vykání) jako předchozí repliky.
    /// - `scene`: proud replik se společným oslovením (živý překlad a předpřeklad souboru zvlášť).
    /// - `urgent`: replika se má ukázat hned, předběhne frontu předpřekladu.
    func translate(_ text: String, to language: String = "cs", scene: String = "live",
                   newScene: Bool = false, urgent: Bool = false, hint: GenderHint = GenderHint(),
                   names: [String: Gender] = [:]) async throws -> String {
        if newScene {
            scenes[scene] = 0
            contexts[scene] = nil
            groupLines[scene] = nil
        }
        // Dva řádky titulků bývají jedna věta, překládají se spolu.
        let original = SubtitleText.flatten(text)
        // Jména postav se nahradí zástupnými jmény stejného rodu a po překladu vrátí ve správném pádě.
        let substitution = NameDeclension.substitute(original, names: Self.declinesNames ? names : [:])
        let source = substitution.text
        let words = source.split(separator: " ").count
        // Krátká citoslovce („Oh.“, „No.“, „Hmm.“) kontext nepotřebují a model se na nich zacyklí;
        // nápověda rodu má smysl už od dvou slov („I'm ready.“ → „Jsem připravená.“).
        var context = Self.usesContext && words >= 3 ? contexts[scene] : nil
        // Předchozí repliku řekl někdo jiného rodu: model by pokračoval v jeho tvarech
        // („Tento týden jsem udělala…“ → „Chceš, abych šla?“ i když mluví muž).
        if hint.speakerCertain, let speaker = hint.speaker, let previous = context?.speaker, previous != speaker {
            context = nil
        }
        var prime = Self.usesGenderHints && words >= 2 ? hint.prime(for: source) : ""
        let agreement = "\(hint.speakerCertain ? hint.speaker?.rawValue ?? "" : "")/\(hint.addresseeCertain ? hint.addressee?.rawValue ?? "" : "")"
        // Značky pro dotrénovaný model: jen jistý rod (hlas, popisek, oslovení) a oslovení podle volby
        // nebo scény. Nejistý odhad by model poslechl a zkazil rod, který by jinak trefil.
        // Oslovení skupiny platí pro tuto a další dvě repliky; pak množné číslo (vy) přebije tykání.
        // Rozpis od jazykového modelu (hint.address) má přednost: zná postavy a vztahy mezi nimi.
        if hint.address == nil, SubtitleText.addressesGroup(source) {
            groupLines[scene] = 3
        }
        let group = hint.address == .plural || hint.address == nil && groupLines[scene, default: 0] > 0
        groupLines[scene] = max(0, groupLines[scene, default: 0] - 1)
        // Volba v nastavení (tykat/vykat všem) platí; „Podle scény“ nechá rozhodnout rozpis.
        let planned = hint.address == .formal ? 1 : hint.address == .informal ? -1 : 0
        let preference = group ? 1 : Self.formalityPreference != 0 ? Self.formalityPreference : planned
        // Zkušební model Hy-MT3 (MLX): rod a oslovení dostane jako pokyn v zadání.
        if HyMT.isSelected {
            return try await HyMTTranslator.shared.translate(
                text, to: language, scene: scene, newScene: newScene,
                hint: Self.usesGenderHints ? hint : GenderHint(), formality: preference, group: group,
                usesContext: Self.usesContext)
        }
        let sceneFormality = scenes[scene, default: 0]
        var tagNames: [String] = []
        if Self.usesGenderHints {
            // Jen když se rod v češtině projeví (minulý čas, podmiňovací způsob, přídavné jméno);
            // jinak by ho model ukázal násilím („Chtěla bys…“ místo „Chceš…“).
            if hint.speakerCertain, let speaker = hint.speaker, GenderCue.speaker(source) {
                tagNames.append(speaker == .female ? "spk_f" : "spk_m")
            }
            if hint.addresseeCertain, let addressee = hint.addressee, GenderCue.addressee(source) {
                tagNames.append(addressee == .female ? "adr_f" : "adr_m")
            }
        }
        if group, tagIDs["grp"] != nil {
            // Model verze 3 zná oslovení skupiny: místo vykání a rodu osloveného značka skupiny.
            tagNames.removeAll { $0.hasPrefix("adr_") }
            tagNames.append("grp")
        } else {
            if preference < 0 || (preference == 0 && sceneFormality <= -2) { tagNames.append("inf") }
            if preference > 0 || (preference == 0 && sceneFormality >= 2) { tagNames.append("frm") }
        }
        let key = [language, prime, agreement, "\(preference)\(group ? "g" : "")", tagNames.joined(separator: ","), context?.source ?? "",
                   original, source].joined(separator: "|")
        let heard = hint.speakerCertain ? hint.speaker : nil
        if let hit = cache[key] { return finish(hit, source: source, scene: scene, speaker: heard, group: group) }
        guard Self.isInstalled else { throw TranslatorError.notInstalled }
        await acquire(urgent: urgent)
        defer { release() }
        if let hit = cache[key] { return finish(hit, source: source, scene: scene, speaker: heard, group: group) }
        try load()
        // Dotrénovaný model dostane značky místo vnucené věty („Jsem žena.“).
        activeTags = supportsTags ? tagNames.compactMap { tagIDs[$0] } : []
        defer { activeTags = [] }
        if supportsTags { prime = "" }
        // Vynucený začátek: nápověda rodu, pak předchozí replika.
        var prior: Context?
        if !prime.isEmpty, let tokens = try await primeTokens(prime, language: language) {
            prior = Context(source: prime, tokens: tokens)
        }
        if let context {
            prior = prior.map { Context(source: $0.source + " " + context.source, tokens: $0.tokens + context.tokens) }
                ?? context
        }
        // Model s kontextem někdy jen zopakuje předchozí repliku („Hmm.“ → „- Kde je? - Kde je?“).
        let previousText = context.flatMap { tokenizer?.decode($0.tokens) } ?? ""
        // Stejně tak nesmí v překladu zůstat nápověda („Jsem žena.“).
        let primeText = prime.isEmpty ? "" : primes[language + "|" + prime].flatMap { tokenizer?.decode($0) } ?? ""
        func usable(_ list: [Candidate]) -> [Candidate] {
            list.filter { candidate in
                !candidate.text.isEmpty && !SubtitleText.looksBroken(candidate.text, source: source)
                    && !SubtitleText.leaksContext(candidate.text, source: source)
                    && [previousText, primeText].allSatisfy { $0.count < 4 || !candidate.text.contains($0) }
            }
        }
        // Zacyklené a prázdné varianty pryč; když nezbyde nic, přeloží se replika bez kontextu,
        // a když ani to ne, zůstane originál (chyba se ukáže jednou).
        let first = try await candidates(for: source, language: language, context: prior)
        var variants = complete(usable(first), source: source)
        if prior != nil, let best = variants.first {
            // S kontextem model někdy dopřeloží zbytek předchozí repliky („Nechtěl bych s ním bojovat,
            // proto…“) nebo část vynechá („Stand.“). Podezřelá délka nebo méně vět → porovnat s překladem bez kontextu.
            let sourceWords = source.split(separator: " ").count
            let words = best.text.split(separator: " ").count
            let suspicious = Double(words) > Double(sourceWords) * 1.2 + 2 || Double(words) < Double(sourceWords) * 0.5
                || SubtitleText.sentenceCount(best.text) != SubtitleText.sentenceCount(source)
            if suspicious {
                let plain = complete(usable(try await candidates(for: source, language: language, context: nil)), source: source)
                if let alone = plain.first {
                    let aloneWords = alone.text.split(separator: " ").count
                    let tooLong = Double(words) > Double(aloneWords) * 1.35 + 2
                    let tooShort = Double(words) < Double(aloneWords) * 0.65 - 1
                    let fewerSentences = SubtitleText.sentenceCount(best.text) < SubtitleText.sentenceCount(alone.text)
                    if tooLong || tooShort || fewerSentences {
                        variants = plain
                        context = nil
                    }
                }
            }
        }
        if variants.isEmpty, prior != nil {
            let plain = try await candidates(for: source, language: language, context: nil)
            variants = complete(usable(plain), source: source)
        }
        guard !variants.isEmpty else {
            contexts[scene] = nil
            throw TranslatorError.badOutput
        }
        var text = Formality.choose(variants.map { $0.text }, scores: variants.map { $0.score },
                                    scene: preference != 0 ? preference * 3 : scenes[scene, default: 0],
                                    margin: preference != 0 ? 0.6 : 0.25, verbs: preference != 0)
        if preference != 0, Formality.of(text, verbs: true) == -preference, context != nil {
            // Oslovení si model mohl vzít z předchozí repliky; zkusí se bez ní (nápověda rodu zůstane).
            var alone: Context?
            if !prime.isEmpty, let tokens = try await primeTokens(prime, language: language) {
                alone = Context(source: prime, tokens: tokens)
            }
            let retry = usable(try await candidates(for: source, language: language, context: alone))
            let other = Formality.choose(retry.map { $0.text }, scores: retry.map { $0.score }, scene: preference * 3,
                                         margin: 0.6, verbs: true)
            if Formality.of(other, verbs: true) == preference, let found = retry.first(where: { $0.text == other }) {
                variants = [found]
                text = other
            }
        }
        var chosen = Translation(text: text, tokens: variants.first { $0.text == text }?.tokens ?? [])
        var contextSource = source
        if !substitution.isEmpty {
            if let restored = NameDeclension.restore(text, substitution) {
                // Do zobrazení skutečná jména; kontext pro další repliku zůstává se zástupnými,
                // ať zdroj a tokeny překladu sedí k sobě.
                chosen = Translation(text: restored, tokens: chosen.tokens)
            } else {
                // Model zástupné jméno vynechal nebo změnil: replika se přeloží s původními jmény.
                let retry = try await candidates(for: original, language: language, context: prior)
                guard let best = usable(retry).first else { throw TranslatorError.badOutput }
                chosen = Translation(text: best.text, tokens: best.tokens)
                contextSource = original
            }
        }
        // Jistý rod mluvčího nebo oslovovaného opraví tvary, které model nápovědě nepřizpůsobil.
        let fixed = GenderAgreement.apply(chosen.text, speaker: hint.speakerCertain ? hint.speaker : nil,
                                          addressee: hint.addresseeCertain ? hint.addressee : nil,
                                          protected: Set(names.keys))
        chosen = Translation(text: fixed, tokens: chosen.tokens)
        if cache.count > 5000 { cache.removeAll() }
        cache[key] = chosen
        return finish(chosen, source: contextSource, scene: scene,
                      speaker: hint.speakerCertain ? hint.speaker : nil, group: group)
    }

    /// Varianty, které přeložily všechny věty originálu, mají přednost („Come. Stand.“ → obě).
    private func complete(_ list: [Candidate], source: String) -> [Candidate] {
        let needed = SubtitleText.sentenceCount(source)
        guard needed > 1 else { return list }
        let whole = list.filter { SubtitleText.sentenceCount($0.text) >= needed }
        return whole.isEmpty ? list : whole
    }

    /// Tokeny přeložené věty-nápovědy; přeloží se jednou a pamatují se.
    private func primeTokens(_ prime: String, language: String) async throws -> [Int]? {
        let key = language + "|" + prime
        if let tokens = primes[key] { return tokens }
        guard let best = try await candidates(for: prime, language: language, context: nil).first,
              !best.tokens.isEmpty else { return nil }
        primes[key] = best.tokens
        return best.tokens
    }

    /// Zapamatuje si oslovení a repliku jako kontext pro další.
    private func finish(_ translation: Translation, source: String, scene: String, speaker: Gender? = nil,
                        group: Bool = false) -> String {
        // Vykání skupině neznamená vykání ve scéně.
        if !group { remember(translation.text, scene: scene) }
        // Překlad s chybějící větou jako kontext nepoužít: další replika by ji dopřeložila a vše by se posunulo.
        let covers = SubtitleText.sentenceCount(translation.text) >= SubtitleText.sentenceCount(source)
        contexts[scene] = translation.tokens.isEmpty || !covers ? nil
            : Context(source: source, tokens: translation.tokens, speaker: speaker)
        return translation.text
    }

    struct BenchmarkResult: Identifiable, Sendable {
        let units: Units
        /// Průměr na repliku; nil = na této jednotce model nejde spustit.
        let milliseconds: Double?
        var id: Units { units }
    }

    /// Změří průměrný čas překladu jedné repliky na každé výpočetní jednotce (v milisekundách).
    func benchmark() async -> [BenchmarkResult] {
        guard Self.isInstalled else { return [] }
        await acquire(urgent: false)
        defer { release() }
        let sentences = ["Are you coming with us tonight?", "I told you, I can't. My mother is sick.",
                         "Sir, may I see your ticket, please?", "We need to talk about what happened last night."]
        var results: [BenchmarkResult] = []
        for units in Units.allCases {
            do {
                encoder = nil
                decoder = nil
                try load(units: units)
                _ = try await candidates(for: "Hello.", language: "cs", context: nil)
                let clock = ContinuousClock()
                let start = clock.now
                var previous: Context?
                for sentence in sentences {
                    let best = try await candidates(for: sentence, language: "cs", context: Self.usesContext ? previous : nil).first
                    previous = best.map { Context(source: sentence, tokens: $0.tokens) }
                }
                let elapsed = clock.now - start
                let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
                results.append(BenchmarkResult(units: units, milliseconds: ms / Double(sentences.count)))
            } catch {
                results.append(BenchmarkResult(units: units, milliseconds: nil))
            }
        }
        // Příště se načte podle nastavení.
        encoder = nil
        decoder = nil
        loadedUnits = nil
        return results
    }

    // MARK: Fronta

    /// Překlady jdou po jednom (paměť, pořadí); naléhavé předbíhají předpřeklad.
    private var running = false
    private var waiting: [(urgent: Bool, continuation: CheckedContinuation<Void, Never>)] = []

    private func acquire(urgent: Bool) async {
        if !running {
            running = true
            return
        }
        await withCheckedContinuation { continuation in
            if urgent, let index = waiting.firstIndex(where: { !$0.urgent }) {
                waiting.insert((urgent, continuation), at: index)
            } else {
                waiting.append((urgent, continuation))
            }
        }
    }

    private func release() {
        if waiting.isEmpty {
            running = false
        } else {
            waiting.removeFirst().continuation.resume()
        }
    }

    private func remember(_ text: String, scene: String) {
        let formality = Formality.of(text)
        guard formality != 0 else { return }
        scenes[scene] = max(-3, min(3, scenes[scene, default: 0] + formality))
    }

    // MARK: Načtení

    private static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: OfflineModelStore.directory.appending(path: "tokenizer.json").path)
    }

    private func load(units: Units = .preferred) throws {
        if encoder != nil, decoder != nil, tokenizer != nil, loadedUnits == units { return }
        let directory = OfflineModelStore.directory
        if tokenizer == nil {
            let data = try Data(contentsOf: directory.appending(path: "tokenizer.json"))
            let config = try JSONDecoder().decode(Config.self, from: data)
            var scores: [String: Double] = [:]
            for entry in config.pieces {
                if entry.count == 2, case .text(let piece) = entry[0], case .number(let score) = entry[1] {
                    scores[piece] = score
                }
            }
            tokenizer = SentencePiece(scores: scores, vocab: config.vocab, targetVocab: config.targetVocab,
                                      pad: config.pad, eos: config.eos, unk: config.unk)
            targets = config.targets ?? [:]
            tagIDs = config.tags ?? [:]
            pad = config.pad
            eos = config.eos
            srcLength = config.srcLength
            decLength = config.decLength
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units.computeUnits
        let encoder = try MLModel(contentsOf: directory.appending(path: "Encoder.mlmodelc"), configuration: configuration)
        let decoder = try MLModel(contentsOf: directory.appending(path: "Decoder.mlmodelc"), configuration: configuration)
        let inputs = decoder.modelDescription.inputDescriptionsByName
        usesCache = inputs["self_k"] != nil
        let ids = usesCache ? inputs["input_ids"] : inputs["decoder_input_ids"]
        batch = ids?.multiArrayConstraint?.shape.first?.intValue ?? 1
        self.encoder = encoder
        self.decoder = decoder
        loadedUnits = units
    }

    // MARK: Překlad

    private struct Beam {
        var tokens: [Int]
        var logProb: Double
        /// Řádek dávky dekodéru (a cache), ve kterém paprsek žije.
        var row = 0
        /// Skóre normalizované délkou (jako `length_penalty = 1` v transformers).
        var score: Double { logProb / Double(max(tokens.count, 1)) }
    }

    /// Varianty překladu seřazené od nejlepší.
    /// S kontextem: zdroj je předchozí + aktuální replika a začátek překladu je vynucený překladem
    /// předchozí repliky; vrací se jen pokračování (překlad aktuální repliky).
    private func candidates(for source: String, language: String, context: Context?) async throws -> [Candidate] {
        guard let encoder, let decoder, let tokenizer else { throw TranslatorError.notInstalled }
        let languageToken = targets[language] ?? targets["cs"]
        var ids = tokenizer.encode(source, prefix: languageToken, extra: activeTags, maxLength: srcLength)
        // Překlad nejvýš 3× delší než zdroj (+8), ať se zacyklení nenatáhne do maximální délky.
        let maxNew = ids.count * 3 + 8
        var forced: [Int] = []
        if let context {
            let joined = tokenizer.encode(context.source + " " + source, prefix: languageToken, extra: activeTags,
                                          maxLength: Int.max)
            // Kontext jen když se celý vejde do zdroje a zbude dost místa na překlad.
            if joined.count <= srcLength, context.tokens.count + 40 < decLength {
                ids = joined
                forced = context.tokens
            }
        }
        let inputIDs = try MLMultiArray(shape: [1, NSNumber(value: srcLength)], dataType: .int32)
        let mask = try MLMultiArray(shape: [1, NSNumber(value: srcLength)], dataType: .int32)
        let idPointer = inputIDs.dataPointer.assumingMemoryBound(to: Int32.self)
        let maskPointer = mask.dataPointer.assumingMemoryBound(to: Int32.self)
        for i in 0..<srcLength {
            idPointer[i] = Int32(i < ids.count ? ids[i] : pad)
            maskPointer[i] = i < ids.count ? 1 : 0
        }
        let encoded = try await encoder.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "input_ids": inputIDs, "attention_mask": mask,
        ]))
        let beams: [Beam]
        if usesCache {
            guard let crossK = encoded.featureValue(for: "cross_k")?.multiArrayValue,
                  let crossV = encoded.featureValue(for: "cross_v")?.multiArrayValue else { throw TranslatorError.badOutput }
            beams = try await beamSearchCached(decoder: decoder, crossK: crossK, crossV: crossV, mask: mask,
                                               prefix: forced, maxNew: maxNew)
        } else {
            guard let hidden = encoded.featureValue(for: "hidden")?.multiArrayValue else { throw TranslatorError.badOutput }
            beams = try await beamSearchLegacy(decoder: decoder, hidden: hidden, mask: mask, prefix: forced, maxNew: maxNew)
        }
        return beams.map { beam in
            var text = SubtitleText.fixSpacing(SubtitleText.collapseEcho(tokenizer.decode(beam.tokens), source: source))
            if !forced.isEmpty { text = SubtitleText.matchCapitalization(text, to: source) }
            return Candidate(text: text, score: beam.score, tokens: beam.tokens)
        }
    }

    /// Vybere z rozšíření nové paprsky a dokončené věty. Stejné pravidlo jako transformers
    /// (early_stopping = false): dokončená věta se bere jen mezi `width` nejlepšími kandidáty.
    /// Vrací true, když už žádný otevřený paprsek nemůže dopadnout lépe.
    private func select(_ expansions: [Beam], width: Int, step: Int,
                        beams: inout [Beam], finished: inout [Beam]) -> Bool {
        let sorted = expansions.sorted { $0.logProb > $1.logProb }
        beams = []
        for (rank, candidate) in sorted.enumerated() {
            if candidate.tokens.last == eos {
                if rank < width {
                    finished.append(Beam(tokens: Array(candidate.tokens.dropLast()), logProb: candidate.logProb))
                }
            } else {
                beams.append(candidate)
            }
            if beams.count == width { break }
        }
        if finished.count >= width {
            let worstKept = finished.map(\.score).sorted(by: >)[width - 1]
            let bestOpen = beams.first.map { $0.logProb / Double(step + 1) } ?? -.infinity
            if bestOpen <= worstKept { return true }
        }
        return beams.isEmpty
    }

    /// Beam search s KV cache (formát 3). Cache paprsků se po každém kroku přeuspořádá podle rodičů.
    private func beamSearchCached(decoder: MLModel, crossK: MLMultiArray, crossV: MLMultiArray,
                                  mask: MLMultiArray, prefix: [Int], maxNew: Int) async throws -> [Beam] {
        guard let constraint = decoder.modelDescription.inputDescriptionsByName["self_k"]?.multiArrayConstraint,
              constraint.shape.count == 5 else { throw TranslatorError.badOutput }
        let shape = constraint.shape
        let (layers, rows, heads, length, dims) = (shape[0].intValue, shape[1].intValue, shape[2].intValue,
                                                   shape[3].intValue, shape[4].intValue)
        let width = min(beamWidth, rows)
        var cacheK = try KVCache(shape: shape, dataType: constraint.dataType)
        var cacheV = try KVCache(shape: shape, dataType: constraint.dataType)
        var spareK = try KVCache(shape: shape, dataType: constraint.dataType)
        var spareV = try KVCache(shape: shape, dataType: constraint.dataType)
        let ids = try MLMultiArray(shape: [NSNumber(value: rows), 1], dataType: .int32)
        let position = try MLMultiArray(shape: [1], dataType: .int32)
        let idPointer = ids.dataPointer.assumingMemoryBound(to: Int32.self)
        let positionPointer = position.dataPointer.assumingMemoryBound(to: Int32.self)

        let limit = min(decLength, length) - 1
        func run(_ step: Int) async throws -> MLFeatureProvider {
            positionPointer[0] = Int32(step)
            return try await decoder.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                "input_ids": ids, "position": position, "self_k": cacheK.array, "self_v": cacheV.array,
                "cross_k": crossK, "cross_v": crossV, "encoder_attention_mask": mask,
            ]))
        }
        // Vynucený začátek (překlad předchozí repliky) jen naplní cache; všechny řádky stejně.
        let forced = Array(prefix.prefix(max(0, limit - 1)))
        for step in forced.indices {
            let token = Int32(step == 0 ? pad : forced[step - 1])
            for row in 0..<rows { idPointer[row * ids.strides[0].intValue] = token }
            let result = try await run(step)
            guard let newK = result.featureValue(for: "new_k")?.multiArrayValue,
                  let newV = result.featureValue(for: "new_v")?.multiArrayValue else { throw TranslatorError.badOutput }
            for row in 0..<rows {
                cacheK.write(newK, from: row, to: row, at: step, layers: layers, heads: heads, dims: dims)
                cacheV.write(newV, from: row, to: row, at: step, layers: layers, heads: heads, dims: dims)
            }
        }

        var beams = [Beam(tokens: [], logProb: 0, row: 0)]
        var finished: [Beam] = []
        var done = false
        for step in forced.count..<min(limit, forced.count + maxNew) {
            for row in 0..<rows {
                let beam = beams[min(row, beams.count - 1)]
                let previous = beam.tokens.last ?? forced.last
                idPointer[row * ids.strides[0].intValue] = Int32(step == 0 ? pad : previous ?? pad)
            }
            let result = try await run(step)
            guard let values = result.featureValue(for: "values")?.multiArrayValue,
                  let indices = result.featureValue(for: "indices")?.multiArrayValue,
                  let newK = result.featureValue(for: "new_k")?.multiArrayValue,
                  let newV = result.featureValue(for: "new_v")?.multiArrayValue else { throw TranslatorError.badOutput }
            let k = width > 1 ? values.shape[1].intValue : 1
            var expansions: [Beam] = []
            for (row, beam) in beams.enumerated() {
                for j in 0..<k {
                    let token = Int(MultiArray.value(indices, [row, j]))
                    // Po vynuceném začátku nesmí překlad hned skončit (jako min_new_tokens=1),
                    // jinak model bere předchozí repliku za celý překlad a vrátí prázdný text.
                    if !forced.isEmpty, step == forced.count, token == eos { continue }
                    // Stejný token potřetí za sebou ne (zacyklení „. . . . .“).
                    if beam.tokens.count >= 2, beam.tokens[beam.tokens.count - 1] == token,
                       beam.tokens[beam.tokens.count - 2] == token { continue }
                    let logProb = MultiArray.value(values, [row, j])
                    expansions.append(Beam(tokens: beam.tokens + [token], logProb: beam.logProb + logProb, row: row))
                }
            }
            done = select(expansions, width: width, step: step - forced.count, beams: &beams, finished: &finished)
            // Nová cache: řádek i dostane historii rodiče a klíč/hodnotu jeho nového tokenu na pozici `step`.
            let parents = beams.map(\.row)
            if parents.enumerated().allSatisfy({ $0.offset == $0.element }) {
                for i in parents.indices {
                    cacheK.write(newK, from: i, to: i, at: step, layers: layers, heads: heads, dims: dims)
                    cacheV.write(newV, from: i, to: i, at: step, layers: layers, heads: heads, dims: dims)
                }
            } else {
                for (i, parent) in parents.enumerated() {
                    spareK.copyHistory(from: cacheK, row: parent, to: i, steps: step, layers: layers, heads: heads, dims: dims)
                    spareV.copyHistory(from: cacheV, row: parent, to: i, steps: step, layers: layers, heads: heads, dims: dims)
                    spareK.write(newK, from: parent, to: i, at: step, layers: layers, heads: heads, dims: dims)
                    spareV.write(newV, from: parent, to: i, at: step, layers: layers, heads: heads, dims: dims)
                }
                swap(&cacheK, &spareK)
                swap(&cacheV, &spareV)
            }
            for i in beams.indices { beams[i].row = i }
            if done { break }
        }
        // Došla délka: otevřené paprsky se počítají mezi kandidáty (jako transformers).
        if !done { finished += beams }
        return finished.sorted { $0.score > $1.score }
    }

    /// Beam search starším dekodérem (formát 2): celá sekvence v každém kroku.
    private func beamSearchLegacy(decoder: MLModel, hidden: MLMultiArray, mask: MLMultiArray,
                                  prefix: [Int], maxNew: Int) async throws -> [Beam] {
        let batch = self.batch
        let width = beamWidth
        let hiddenCount = hidden.count
        let channels = hiddenCount / srcLength
        // Výstup kodéru a maska se zopakují pro každý řádek dávky.
        let tiledHidden = try MLMultiArray(shape: [NSNumber(value: batch), NSNumber(value: srcLength),
                                                   NSNumber(value: channels)], dataType: .float32)
        let tiledMask = try MLMultiArray(shape: [NSNumber(value: batch), NSNumber(value: srcLength)], dataType: .int32)
        let hiddenTarget = tiledHidden.dataPointer.assumingMemoryBound(to: Float.self)
        let maskTarget = tiledMask.dataPointer.assumingMemoryBound(to: Int32.self)
        let maskSource = mask.dataPointer.assumingMemoryBound(to: Int32.self)
        for row in 0..<batch {
            for position in 0..<srcLength {
                for channel in 0..<channels {
                    hiddenTarget[(row * srcLength + position) * channels + channel] =
                        Float(MultiArray.value(hidden, [0, position, channel]))
                }
                maskTarget[row * srcLength + position] = maskSource[position]
            }
        }
        let decoderIDs = try MLMultiArray(shape: [NSNumber(value: batch), NSNumber(value: decLength)], dataType: .int32)
        let idPointer = decoderIDs.dataPointer.assumingMemoryBound(to: Int32.self)
        let index = try MLMultiArray(shape: [1], dataType: .int32)

        let forced = Array(prefix.prefix(max(0, decLength - 2)))
        var beams = [Beam(tokens: [], logProb: 0)]
        var finished: [Beam] = []
        var done = false
        for step in forced.count..<min(decLength - 1, forced.count + maxNew) {
            index[0] = NSNumber(value: step)
            var expansions: [Beam] = []
            var offset = 0
            while offset < beams.count {
                let chunk = Array(beams[offset..<min(offset + batch, beams.count)])
                for row in 0..<batch {
                    let tokens = forced + chunk[min(row, chunk.count - 1)].tokens
                    for t in 0..<decLength {
                        idPointer[row * decLength + t] = Int32(t == 0 ? pad : (t - 1 < tokens.count ? tokens[t - 1] : pad))
                    }
                }
                let result = try await decoder.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                    "decoder_input_ids": decoderIDs, "encoder_hidden_states": tiledHidden,
                    "encoder_attention_mask": tiledMask, "index": index,
                ]))
                guard let logits = result.featureValue(for: "logits")?.multiArrayValue else { throw TranslatorError.badOutput }
                let vocabSize = logits.shape.last?.intValue ?? logits.count / batch
                for (row, beam) in chunk.enumerated() {
                    for (token, logProb) in topLogProbs(logits, row: row, vocabSize: vocabSize, k: 2 * width)
                    where (forced.isEmpty || step > forced.count || token != eos)
                        && !(beam.tokens.count >= 2 && beam.tokens.suffix(2).allSatisfy { $0 == token }) {
                        expansions.append(Beam(tokens: beam.tokens + [token], logProb: beam.logProb + logProb))
                    }
                }
                offset += batch
            }
            done = select(expansions, width: width, step: step - forced.count, beams: &beams, finished: &finished)
            if done { break }
        }
        if !done { finished += beams }
        return finished.sorted { $0.score > $1.score }
    }

    /// `k` nejpravděpodobnějších tokenů v řádku (log-softmax), bez výplně.
    private func topLogProbs(_ logits: MLMultiArray, row: Int, vocabSize: Int, k: Int) -> [(Int, Double)] {
        var values = [Float](repeating: 0, count: vocabSize)
        for i in 0..<vocabSize { values[i] = Float(MultiArray.value(logits, [row, i])) }
        if pad < vocabSize { values[pad] = -.infinity }
        var maxValue: Float = 0
        vDSP_maxv(values, 1, &maxValue, vDSP_Length(vocabSize))
        var shifted = [Float](repeating: 0, count: vocabSize)
        var negMax = -maxValue
        vDSP_vsadd(values, 1, &negMax, &shifted, 1, vDSP_Length(vocabSize))
        var count = Int32(vocabSize)
        var exps = [Float](repeating: 0, count: vocabSize)
        vvexpf(&exps, shifted, &count)
        var sum: Float = 0
        vDSP_sve(exps, 1, &sum, vDSP_Length(vocabSize))
        let logSum = Double(maxValue) + log(Double(sum))
        var top: [(Int, Float)] = []
        for (i, value) in values.enumerated() where value > (top.count < k ? -.infinity : top[k - 1].1) {
            top.append((i, value))
            top.sort { $0.1 > $1.1 }
            if top.count > k { top.removeLast() }
        }
        return top.map { ($0.0, Double($0.1) - logSum) }
    }
}

/// Čtení prvků MLMultiArray podle skutečných kroků (Core ML může mít řádky zarovnané).
enum MultiArray {
    static func value(_ array: MLMultiArray, _ index: [Int]) -> Double {
        var offset = 0
        for (i, value) in index.enumerated() { offset += value * array.strides[i].intValue }
        return element(array.dataPointer, array.dataType, offset)
    }

    static func element(_ pointer: UnsafeMutableRawPointer, _ type: MLMultiArrayDataType, _ offset: Int) -> Double {
        switch type {
        case .float16: Double(pointer.assumingMemoryBound(to: Float16.self)[offset])
        case .float32: Double(pointer.assumingMemoryBound(to: Float.self)[offset])
        case .double: pointer.assumingMemoryBound(to: Double.self)[offset]
        case .int32: Double(pointer.assumingMemoryBound(to: Int32.self)[offset])
        default: 0
        }
    }

    static func setElement(_ pointer: UnsafeMutableRawPointer, _ type: MLMultiArrayDataType, _ offset: Int, _ value: Double) {
        switch type {
        case .float16: pointer.assumingMemoryBound(to: Float16.self)[offset] = Float16(value)
        case .float32: pointer.assumingMemoryBound(to: Float.self)[offset] = Float(value)
        case .double: pointer.assumingMemoryBound(to: Double.self)[offset] = value
        default: break
        }
    }

    static func elementSize(_ type: MLMultiArrayDataType) -> Int {
        switch type {
        case .float16: 2
        case .double: 8
        default: 4
        }
    }
}

/// KV cache dekodéru [vrstvy, paprsky, hlavy, pozice, rozměr hlavy].
private struct KVCache {
    let array: MLMultiArray
    private let strides: [Int]
    private let size: Int

    init(shape: [NSNumber], dataType: MLMultiArrayDataType) throws {
        array = try MLMultiArray(shape: shape, dataType: dataType)
        strides = array.strides.map(\.intValue)
        size = MultiArray.elementSize(dataType)
        // Nevyplněné pozice se maskují, ale nesmí obsahovat NaN (0 × NaN = NaN).
        let bytes = strides[0] * shape[0].intValue * size
        memset(array.dataPointer, 0, bytes)
    }

    private func offset(_ layer: Int, _ row: Int, _ head: Int, _ step: Int) -> Int {
        layer * strides[0] + row * strides[1] + head * strides[2] + step * strides[3]
    }

    /// Historie pozic 0..<steps paprsku `row` ze `source` do řádku `target`.
    mutating func copyHistory(from source: KVCache, row: Int, to target: Int, steps: Int,
                              layers: Int, heads: Int, dims: Int) {
        guard steps > 0 else { return }
        let base = array.dataPointer
        let from = source.array.dataPointer
        let contiguous = strides[4] == 1 && strides[3] == dims && source.strides == strides
        for layer in 0..<layers {
            for head in 0..<heads {
                if contiguous {
                    memcpy(base + offset(layer, target, head, 0) * size,
                           from + source.offset(layer, row, head, 0) * size, steps * dims * size)
                } else {
                    for step in 0..<steps {
                        for d in 0..<dims {
                            let value = MultiArray.element(from, source.array.dataType,
                                                           source.offset(layer, row, head, step) + d * source.strides[4])
                            MultiArray.setElement(base, array.dataType, offset(layer, target, head, step) + d * strides[4], value)
                        }
                    }
                }
            }
        }
    }

    /// Klíč/hodnota nového tokenu (`new_k` [vrstvy, paprsky, hlavy, rozměr]) z řádku `source` na pozici `step`.
    mutating func write(_ new: MLMultiArray, from source: Int, to target: Int, at step: Int,
                        layers: Int, heads: Int, dims: Int) {
        let newStrides = new.strides.map(\.intValue)
        let base = array.dataPointer
        let from = new.dataPointer
        let sameType = new.dataType == array.dataType && newStrides[3] == 1 && strides[4] == 1
        for layer in 0..<layers {
            for head in 0..<heads {
                let sourceOffset = layer * newStrides[0] + source * newStrides[1] + head * newStrides[2]
                let targetOffset = offset(layer, target, head, step)
                if sameType {
                    memcpy(base + targetOffset * size, from + sourceOffset * size, dims * size)
                } else {
                    for d in 0..<dims {
                        let value = MultiArray.element(from, new.dataType, sourceOffset + d * newStrides[3])
                        MultiArray.setElement(base, array.dataType, targetOffset + d * strides[4], value)
                    }
                }
            }
        }
    }
}
