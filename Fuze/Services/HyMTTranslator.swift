import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import Observation
import Tokenizers

/// Překladový model Hy-MT3 1.8B (Tencent) v MLX, 8 bitů, asi 1,9 GB. Běží celý v zařízení na GPU.
/// Zkušební alternativa k OPUS-MT: větší a pomalejší, ale chápe kontext a pokyny (rod, oslovení).
enum HyMT {
    /// Který offline model překládá: "opus" (výchozí) nebo "hymt".
    static let engineKey = "offlineEngine"
    static var isSelected: Bool { UserDefaults.standard.string(forKey: engineKey) == "hymt" }

    /// Původní model, nebo dotrénovaný na české titulky (notebooks/train_hymt_kaggle.ipynb).
    enum Source: String, CaseIterable, Identifiable {
        case original, trained
        var id: String { rawValue }
        var name: String { self == .original ? "Původní (Tencent)" : "Dotrénovaný na titulky" }
        var repository: String {
            self == .original ? "netprojects/Hy-MT3-1.8B-MLX-8bit" : "Anriell/Hy-MT3-1.8B-cs-subs-MLX-8bit"
        }
        var folder: String { self == .original ? "hy-mt3-1.8b-8bit" : "hy-mt3-1.8b-cs-subs" }
    }
    static let sourceKey = "hyMTSource"
    nonisolated static var source: Source {
        Source(rawValue: UserDefaults.standard.string(forKey: sourceKey) ?? "") ?? .original
    }
    nonisolated static var repository: String { source.repository }

    /// Soubory modelu; velké váhy poslední, ať se případně stahují znovu jen ony.
    static let files = ["config.json", "generation_config.json", "tokenizer_config.json", "chat_template.jinja",
                        "tokenizer.json", "model.safetensors.index.json", "model.safetensors"]
    /// Soubory, které nemusí v repozitáři být (značka dotrénovaného modelu).
    static let optionalFiles = ["fuze_tagged.json"]
    static let approximateBytes: Int64 = 1_920_000_000

    nonisolated static var directory: URL {
        OfflineModelStore.modelsDirectory.appending(path: source.folder, directoryHint: .isDirectory)
    }
    nonisolated static var marker: URL { directory.appending(path: "installed.txt") }
    nonisolated static var isDownloaded: Bool { FileManager.default.fileExists(atPath: marker.path) }
    nonisolated static var isInstalled: Bool { isDownloaded || external != nil }

    /// Složka s modelem z jiné aplikace (třeba AIChat: Soubory › Na mém iPhonu › AIChat › Models › MLX),
    /// vybraná v Souborech; model se nekopíruje, čte se na místě.
    static let externalKey = "hyMTExternalFolder"
    nonisolated static var external: URL? {
        guard let data = UserDefaults.standard.data(forKey: externalKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) else { return nil }
        if stale, url.startAccessingSecurityScopedResource() {
            defer { url.stopAccessingSecurityScopedResource() }
            if let fresh = try? url.bookmarkData() { UserDefaults.standard.set(fresh, forKey: externalKey) }
        }
        return url
    }

    /// Model, ze kterého se překládá: připojená složka má přednost před staženým.
    nonisolated static var modelDirectory: URL { external ?? directory }

    /// Model dotrénovaný na poznámky o rodu a oslovení (značka fuze_tagged.json z notebooku):
    /// poznámky se mu posílají vždy, původnímu jen na přání.
    nonisolated static var isTagged: Bool {
        let folder = modelDirectory
        let access = external != nil && folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        return FileManager.default.fileExists(atPath: folder.appending(path: "fuze_tagged.json").path)
    }

    /// Kontrola vybrané složky: MLX model (config.json a váhy safetensors) s architekturou Hunyuan.
    nonisolated static func validate(_ folder: URL) -> String? {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        guard files.contains("config.json"), files.contains(where: { $0.hasSuffix(".safetensors") }) else {
            return "Ve složce není MLX model (chybí config.json nebo soubory .safetensors). Vyber složku modelu, ne celou složku Models."
        }
        guard files.contains("tokenizer.json") else { return "Ve složce chybí tokenizer.json." }
        let config = (try? Data(contentsOf: folder.appending(path: "config.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let type = config?["model_type"] as? String ?? ""
        guard type.hasPrefix("hunyuan") else {
            return "Tohle není model Hy-MT (typ \(type.isEmpty ? "neznámý" : type)). Vyber složku s Hy-MT3."
        }
        return nil
    }
}

/// Parametry generování Hy-MT3, nastavitelné v aplikaci. Výchozí podle doporučení Tencentu
/// (top_p 0,6, top_k 20, opakování 1,05), jen teplota nižší, ať překlad nekolísá.
struct HyMTParameters: Equatable, Sendable {
    var temperature: Double = 0.2
    var topP: Double = 0.6
    var minP: Double = 0
    var topK: Int = 20
    var repetitionPenalty: Double = 1.05
    /// Nejvýš tokenů na jednu repliku.
    var maxTokens: Int = 400
    /// Kolik předchozích replik scény dostane model jako kontext.
    var contextLines: Int = 2
    /// Poznámky o rodu a oslovení v zadání. Výchozí vypnuto: malý model s nimi překládá hůř.
    var instructions: Bool = false

    static let defaults = HyMTParameters()

    enum Key: String, CaseIterable {
        case temperature = "hyMTTemperature", topP = "hyMTTopP", minP = "hyMTMinP", topK = "hyMTTopK"
        case repetitionPenalty = "hyMTRepetition", maxTokens = "hyMTMaxTokens", contextLines = "hyMTContextLines"
        case instructions = "hyMTInstructions"
    }

    static var current: HyMTParameters {
        let store = UserDefaults.standard
        func double(_ key: Key, _ fallback: Double) -> Double { store.object(forKey: key.rawValue) as? Double ?? fallback }
        func int(_ key: Key, _ fallback: Int) -> Int { store.object(forKey: key.rawValue) as? Int ?? fallback }
        let base = HyMTParameters.defaults
        return HyMTParameters(temperature: double(.temperature, base.temperature), topP: double(.topP, base.topP),
                              minP: double(.minP, base.minP), topK: int(.topK, base.topK),
                              repetitionPenalty: double(.repetitionPenalty, base.repetitionPenalty),
                              maxTokens: int(.maxTokens, base.maxTokens), contextLines: int(.contextLines, base.contextLines),
                              instructions: store.object(forKey: Key.instructions.rawValue) as? Bool ?? base.instructions)
    }

    static func reset() {
        Key.allCases.forEach { UserDefaults.standard.removeObject(forKey: $0.rawValue) }
    }

    /// Krátký otisk pro klíč uložených překladů: jiné parametry přeloží film znovu.
    var signature: String {
        String(format: "t%.2fp%.2fm%.2fk%dr%.2fx%dc%d%@", temperature, topP, minP, topK, repetitionPenalty, maxTokens,
               contextLines, instructions ? "i" : "")
    }
}

/// Stažení a smazání modelu Hy-MT3 (z Hugging Face, soubor po souboru).
@MainActor
@Observable
final class HyMTModelStore {
    static let shared = HyMTModelStore()

    private(set) var isInstalled = HyMT.isInstalled
    /// Název připojené složky z jiné aplikace.
    private(set) var externalName = HyMT.external?.lastPathComponent
    private(set) var progress: Double? = nil
    var error: String? = nil
    @ObservationIgnored private var task: Task<Void, Never>? = nil

    var sizeOnDisk: Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(at: HyMT.directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        guard HyMT.isDownloaded else { return 0 }
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    func download() {
        guard task == nil else { return }
        error = nil
        progress = 0
        task = Task { await run() }
    }

    func cancel() {
        task?.cancel()
    }

    func remove() async {
        await HyMTTranslator.shared.unload()
        try? FileManager.default.removeItem(at: HyMT.directory)
        isInstalled = HyMT.isInstalled
    }

    /// Po přepnutí původního a dotrénovaného modelu.
    func refresh() async {
        await HyMTTranslator.shared.unload()
        isInstalled = HyMT.isInstalled
        error = nil
    }

    /// Připojí složku s modelem vybranou v Souborech.
    func connect(_ folder: URL) async {
        error = nil
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        if let problem = HyMT.validate(folder) {
            error = problem
            return
        }
        do {
            UserDefaults.standard.set(try folder.bookmarkData(), forKey: HyMT.externalKey)
        } catch {
            self.error = "Složku se nepodařilo připojit: \(error.localizedDescription)"
            return
        }
        await HyMTTranslator.shared.unload()
        externalName = folder.lastPathComponent
        isInstalled = true
    }

    func disconnect() async {
        await HyMTTranslator.shared.unload()
        UserDefaults.standard.removeObject(forKey: HyMT.externalKey)
        externalName = nil
        isInstalled = HyMT.isInstalled
    }

    private func run() async {
        defer {
            task = nil
            progress = nil
        }
        do {
            let directory = HyMT.directory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var url = OfflineModelStore.modelsDirectory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
            let free = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage ?? .max
            guard free > HyMT.approximateBytes + 300_000_000 else {
                throw NSError(domain: "Fuze", code: 4, userInfo: [NSLocalizedDescriptionKey:
                    "Na model je potřeba asi 2,2 GB volného místa."])
            }
            for file in HyMT.files + HyMT.optionalFiles {
                try Task.checkCancellation()
                let target = directory.appending(path: file)
                // Hotové soubory z přerušeného stahování se nestahují znovu.
                if FileManager.default.fileExists(atPath: target.path) { continue }
                let source = URL(string: "https://huggingface.co/\(HyMT.repository)/resolve/main/\(file)")!
                let tracker = DownloadTracker()
                let weights = file == "model.safetensors"
                let watcher = Task { @MainActor in
                    while !Task.isCancelled {
                        if weights, let fraction = tracker.task?.progress.fractionCompleted { self.progress = fraction }
                        try? await Task.sleep(for: .milliseconds(400))
                    }
                }
                defer { watcher.cancel() }
                let (temporary, response) = try await URLSession.shared.download(from: source, delegate: tracker)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 404, HyMT.optionalFiles.contains(file) { continue }
                if status == 404, file == "config.json", HyMT.source == .trained {
                    throw NSError(domain: "Fuze", code: 6, userInfo: [NSLocalizedDescriptionKey:
                        "Dotrénovaný model zatím není na Hugging Face (\(HyMT.repository)). Spusť notebook na Kaggle."])
                }
                guard status == 200 else {
                    throw NSError(domain: "Fuze", code: 5, userInfo: [NSLocalizedDescriptionKey:
                        "Soubor \(file) se nepodařilo stáhnout (\((response as? HTTPURLResponse)?.statusCode ?? 0))."])
                }
                try FileManager.default.moveItem(at: temporary, to: target)
            }
            try "\(HyMT.repository)\n".write(to: HyMT.marker, atomically: true, encoding: .utf8)
            isInstalled = true
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Zjistí úlohu stahování, aby šel ukazovat průběh.
private final class DownloadTracker: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private(set) var task: URLSessionTask?
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) { self.task = task }
}

/// Tokenizér ze swift-transformers pro MLX.
private struct TokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let upstream = try await Tokenizers.AutoTokenizer.from(modelFolder: directory, strict: false)
        return TokenizerBridge(upstream: upstream)
    }
}

private struct TokenizerBridge: MLXLMCommon.Tokenizer, @unchecked Sendable {
    let upstream: any Tokenizers.Tokenizer

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }
    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }
    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }
    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
                           additionalContext: [String: any Sendable]?) throws -> [Int] {
        try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
    }
}

/// Překlad replik modelem Hy-MT3. Pamatuje si předchozí repliky scény jako kontext.
actor HyMTTranslator {
    static let shared = HyMTTranslator()

    private var container: ModelContainer?
    /// Načtený model je dotrénovaný na poznámky (zjistí se při načtení).
    private var tagged = false
    /// Připojená složka z jiné aplikace, ke které je otevřený přístup.
    private var accessed: URL?
    /// Předchozí repliky scény: originál a překlad.
    private var history: [String: [(source: String, translation: String)]] = [:]
    private var cache: [String: String] = [:]

    func unload() {
        container = nil
        accessed?.stopAccessingSecurityScopedResource()
        accessed = nil
        cache = [:]
        MLX.GPU.clearCache()
    }

    private func load() async throws -> ModelContainer {
        if let container { return container }
        guard HyMT.isInstalled else { throw OfflineTranslator.TranslatorError.notInstalled }
        // Mezipaměť GPU omezená, ať model s přehrávačem nevyčerpá paměť.
        MLX.GPU.set(cacheLimit: 256 * 1024 * 1024)
        let folder = HyMT.modelDirectory
        if let external = HyMT.external, external == folder, external.startAccessingSecurityScopedResource() {
            accessed = external
        }
        tagged = HyMT.isTagged
        let loaded = try await loadModelContainer(from: folder, using: TokenizerLoader())
        container = loaded
        return loaded
    }

    /// Načte model a přeloží krátkou větu, ať první replika ve filmu nečeká.
    func prewarm() async {
        _ = try? await generate(HyMTPrompt.user(text: "Hello.", target: "cs", previous: [], notes: []), maxTokens: 8)
    }

    /// - `formality`: 1 vykat, -1 tykat, 0 nechat na modelu; `group`: mluví ke skupině.
    func translate(_ text: String, to language: String, scene: String, newScene: Bool, hint: GenderHint,
                   formality: Int, group: Bool, usesContext: Bool) async throws -> String {
        if newScene { history[scene] = nil }
        let parameters = HyMTParameters.current
        let source = SubtitleText.flatten(text)
        let recent = usesContext && source.split(separator: " ").count >= 3
            ? Array(history[scene, default: []].suffix(parameters.contextLines)) : []
        let previous = recent.map(\.source)
        _ = try await load()  // zjistí i to, jestli je model dotrénovaný na poznámky
        let notes = parameters.instructions || tagged
            ? HyMTPrompt.notes(hint: hint, formality: formality, group: group) : []
        let prompt = HyMTPrompt.user(text: source, target: language, previous: previous, notes: notes)
        let key = parameters.signature + "|" + prompt
        let result: String
        if let hit = cache[key] {
            result = hit
        } else {
            let words = source.split(separator: " ").count
            let limit = min(parameters.maxTokens, 24 + words * 6)
            func cleaned(_ output: String) -> String {
                HyMTPrompt.clean(output, source: source, previousTranslations: recent.map(\.translation),
                                 previousSources: previous)
            }
            var text = cleaned(try await generate(prompt, maxTokens: limit, parameters: parameters))
            // Přidal věty navíc (zopakovaný kontext) nebo nic nezbylo: znovu bez kontextu.
            let sourceWords = source.split(separator: " ").count
            if !previous.isEmpty, text.isEmpty || text.split(separator: " ").count > sourceWords * 2 + 4 {
                let alone = HyMTPrompt.user(text: source, target: language, previous: [], notes: notes)
                text = HyMTPrompt.clean(try await generate(alone, maxTokens: limit, parameters: parameters), source: source)
            }
            // Oslovení, které model nedodržel (tykání skupině nebo místo vykání), zkusí ještě dvakrát
            // s volnějším výběrem slov; vezme první variantu se správným oslovením.
            let wanted = group ? 1 : formality
            if wanted != 0, Formality.of(text, verbs: true) == -wanted {
                var looser = parameters
                looser.temperature = max(0.4, parameters.temperature)
                looser.topP = max(0.7, parameters.topP)
                let firstWords = Double(text.split(separator: " ").count)
                for _ in 0..<2 {
                    let retry = cleaned(try await generate(prompt, maxTokens: limit, parameters: looser))
                    // Jen varianta podobné délky; volnější výběr slov jinak umí vymyslet nesmysl.
                    let words = Double(retry.split(separator: " ").count)
                    if !retry.isEmpty, words >= firstWords * 0.6, words <= firstWords * 1.6 + 1,
                       Formality.of(retry, verbs: true) != -wanted {
                        text = retry
                        break
                    }
                }
            }
            // Rod mluvčího a osloveného, když ho model nedodržel („Byl jsem…“ i když mluví žena).
            text = GenderAgreement.apply(text, speaker: hint.speakerCertain ? hint.speaker : nil,
                                         addressee: hint.addresseeCertain && !group ? hint.addressee : nil)
            result = text
            guard !result.isEmpty else { throw OfflineTranslator.TranslatorError.badOutput }
            cache[key] = result
        }
        history[scene] = Array((history[scene, default: []] + [(source, result)]).suffix(8))
        return result
    }

    private func generate(_ prompt: String, maxTokens: Int,
                          parameters settings: HyMTParameters = .current) async throws -> String {
        let container = try await load()
        let parameters = GenerateParameters(
            maxTokens: maxTokens, temperature: Float(settings.temperature), topP: Float(settings.topP),
            topK: settings.topK, minP: Float(settings.minP),
            repetitionPenalty: settings.repetitionPenalty > 1.001 ? Float(settings.repetitionPenalty) : nil)
        return try await container.perform { context in
            let input = try await context.processor.prepare(input: UserInput(prompt: prompt))
            let result = try MLXLMCommon.generate(input: input, parameters: parameters, context: context) {
                (_: [Int]) -> GenerateDisposition in .more
            }
            return result.output
        }
    }
}
