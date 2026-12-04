import CryptoKit
import Foundation

/// Rozpis oslovení a rodu pro celý soubor titulků od jazykového modelu (Gemini, Claude, ChatGPT).
/// Model jen označí repliky (tykání/vykání/množné číslo, rod mluvčího a osloveného), překládá
/// offline model. Rozpis se uloží k titulkům, takže napodruhé už internet není potřeba.
actor AddressPlanner {
    static let shared = AddressPlanner()

    static let enabledKey = "offlineAIAddress"
    static var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    /// První služba s uloženým klíčem; Gemini má nejštědřejší bezplatný limit.
    static var provider: LLMTranslator.Provider? {
        [.gemini, .claude, .openai].first { $0.key != nil }
    }

    /// Replik na jeden požadavek (odpověď je krátká, vejde se jich hodně).
    static let batchSize = 150

    private static var directory: URL {
        URL.cachesDirectory.appending(path: "AddressPlans", directoryHint: .isDirectory)
    }

    /// Rozpis pro repliky v časovém pořadí. Začne dávkou u `start` (aktuální pozice), pak dál a nakonec
    /// začátek; po každé dávce zavolá `update` se vším, co už je známé.
    func plan(lines: [String], start: Int, work: String, characters: [(name: String, gender: Gender)],
              provider: LLMTranslator.Provider,
              update: @Sendable ([String: AddressNote]) async -> Void) async throws {
        guard let key = provider.key else { throw LLMTranslator.LLMError.noKey(provider.name) }
        var seen = Set<String>()
        let unique = lines.filter { SubtitleText.hasLetters($0) && seen.insert($0).inserted }
        guard !unique.isEmpty else { return }
        let file = Self.file(for: unique, work: work, provider: provider)
        var notes: [String: AddressNote] = (try? Data(contentsOf: file))
            .flatMap { try? JSONDecoder().decode([String: AddressNote].self, from: $0) } ?? [:]
        var codes: [String: String] = [:]
        if !notes.isEmpty { await update(notes) }

        let chunks = stride(from: 0, to: unique.count, by: Self.batchSize).map {
            $0..<min($0 + Self.batchSize, unique.count)
        }
        let startText = start < lines.count ? lines[start] : unique[0]
        let first = chunks.firstIndex { unique[$0].contains(startText) } ?? 0
        let ordered = Array(chunks[first...]) + Array(chunks[..<first])
        for range in ordered {
            try Task.checkCancellation()
            let chunk = Array(unique[range])
            guard chunk.contains(where: { notes[$0] == nil }) else { continue }
            let previous = unique[max(0, range.lowerBound - 10)..<range.lowerBound].map {
                (line: SubtitleText.flatten($0), code: codes[$0] ?? "")
            }
            let result = try await request(chunk.map(SubtitleText.flatten), previous: previous, work: work,
                                           characters: characters, provider: provider, key: key)
            for (line, code) in zip(chunk, result) {
                notes[line] = AddressPrompt.note(code)
                codes[line] = code
            }
            try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(notes) { try? data.write(to: file) }
            await update(notes)
        }
    }

    private func request(_ lines: [String], previous: [(line: String, code: String)], work: String,
                         characters: [(name: String, gender: Gender)], provider: LLMTranslator.Provider,
                         key: String) async throws -> [String] {
        let user = AddressPrompt.user(lines: lines, previous: previous, work: work, characters: characters)
        var attempt = 0
        while true {
            attempt += 1
            do {
                let reply = try await LLMTranslator.send(system: AddressPrompt.system, user: user, provider: provider,
                                                         model: provider.model, key: key)
                if let codes = AddressPrompt.parse(reply, count: lines.count) { return codes }
                guard lines.count > 1 else { return [""] }
                if attempt >= 2 {
                    // Nesedí počet řádků: menší dávku zvládne model spolehlivěji.
                    let half = lines.count / 2
                    return try await request(Array(lines[..<half]), previous: previous, work: work,
                                             characters: characters, provider: provider, key: key)
                        + request(Array(lines[half...]), previous: [], work: work, characters: characters,
                                  provider: provider, key: key)
                }
            } catch let error as LLMTranslator.LLMError where error.isTemporary {
                guard attempt < 5 else { throw error }
                var wait = 4 * attempt
                if case .http(429, _) = error { wait = 20 * attempt }
                try await Task.sleep(for: .seconds(wait))
            }
        }
    }

    private static func file(for lines: [String], work: String, provider: LLMTranslator.Provider) -> URL {
        let raw = ([work, provider.rawValue, provider.model] + lines).joined(separator: "\n")
        let hash = SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(hash).json")
    }
}
