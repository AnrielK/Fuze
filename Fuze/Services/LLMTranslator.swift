import Foundation

/// Překlad titulků jazykovým modelem přes API (Gemini, ChatGPT) s vlastním klíčem.
/// Repliky se posílají po dávkách (jeden požadavek na desítky replik), takže se vejde i do
/// bezplatných limitů: dvouhodinový film je zhruba 15–30 požadavků.
actor LLMTranslator {
    static let shared = LLMTranslator()

    enum Provider: String, CaseIterable, Sendable {
        case gemini, openai

        var name: String { self == .gemini ? "Gemini" : "ChatGPT" }
        var keychainKey: String { self == .gemini ? "geminiKey" : "openaiKey" }
        var modelKey: String { "llmModel." + rawValue }
        /// Výchozí model; názvy se mění, v nastavení jde zadat jiný.
        var defaultModel: String { self == .gemini ? "gemini-flash-latest" : "gpt-5-mini" }
        var keyURL: URL {
            URL(string: self == .gemini ? "https://aistudio.google.com/apikey" : "https://platform.openai.com/api-keys")!
        }

        var key: String? {
            Keychain.read(keychainKey).flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        var model: String {
            let value = UserDefaults.standard.string(forKey: modelKey)?.trimmingCharacters(in: .whitespaces) ?? ""
            return value.isEmpty ? defaultModel : value
        }
    }

    enum LLMError: LocalizedError {
        case noKey(String), http(Int, String), badReply

        /// Chyba na straně služby (přetížení, limit), ne špatný klíč.
        var isTemporary: Bool {
            if case .http(let status, _) = self { return [429, 500, 502, 503, 504].contains(status) }
            return false
        }

        var errorDescription: String? {
            switch self {
            case .noKey(let name): "Chybí API klíč pro \(name)."
            case .http(401, _), .http(403, _): "Neplatný API klíč nebo model není dostupný."
            case .http(429, _): "Vyčerpaný limit požadavků, zkus to později."
            case .http(503, _): "Model je teď přetížený (chyba 503), zkus to za chvíli nebo jiný model."
            case .http(let status, let message): "Chyba \(status): \(message)"
            case .badReply: "Model vrátil odpověď v nečekaném tvaru."
            }
        }
    }

    /// Velikost dávky (repliky na jeden požadavek).
    static let batchSize = 60

    /// Přeložené repliky (přesný text titulku → překlad) a posledních pár pro návaznost.
    private var memory: [String: String] = [:]
    private var recent: [(source: String, translation: String)] = []
    private var busy = false

    func cached(_ text: String) -> String? { memory[text] }

    func reset() {
        memory = [:]
        recent = []
    }

    /// Přeloží repliku; spolu s ní pošle `upcoming` (další ještě nepřeložené repliky), aby se
    /// nemusel posílat požadavek na každou zvlášť.
    func translate(_ text: String, upcoming: [String], provider: Provider, target: String,
                   characters: [(name: String, gender: Gender)]) async throws -> String {
        if let hit = memory[text] { return hit }
        _ = try await translate(batch: [text] + upcoming, provider: provider, target: target, characters: characters)
        guard let result = memory[text] else { throw LLMError.badReply }
        return result
    }

    /// Přeloží repliky (už přeložené přeskočí) a vrátí překlady ve stejném pořadí.
    @discardableResult
    func translate(batch texts: [String], provider: Provider, target: String,
                   characters: [(name: String, gender: Gender)]) async throws -> [String] {
        // Jeden požadavek najednou: limity API a ať se stejné repliky neposílají dvakrát.
        while busy { try await Task.sleep(for: .milliseconds(100)) }
        busy = true
        defer { busy = false }
        var seen = Set<String>()
        let pending = texts.filter { memory[$0] == nil && SubtitleText.hasLetters($0) && seen.insert($0).inserted }
        for start in stride(from: 0, to: pending.count, by: Self.batchSize) {
            let chunk = Array(pending[start..<min(start + Self.batchSize, pending.count)])
            let results = try await request(chunk, provider: provider, target: target, characters: characters)
            for (source, translation) in zip(chunk, results) {
                memory[source] = translation
                recent.append((SubtitleText.flatten(source), SubtitleText.flatten(translation)))
            }
            recent = Array(recent.suffix(8))
        }
        return texts.map { memory[$0] ?? $0 }
    }

    private func request(_ lines: [String], provider: Provider, target: String,
                         characters: [(name: String, gender: Gender)]) async throws -> [String] {
        guard let key = provider.key else { throw LLMError.noKey(provider.name) }
        let system = LLMPrompt.system(target: target)
        let user = LLMPrompt.user(lines: lines, previous: recent, characters: characters)
        var attempt = 0
        while true {
            attempt += 1
            do {
                let reply = try await Self.send(system: system, user: user, provider: provider, model: provider.model,
                                                key: key)
                if let parsed = LLMPrompt.parse(reply, count: lines.count) { return parsed }
                // Nesedí počet řádků: menší dávku zvládne model spolehlivěji.
                guard lines.count > 1 else { throw LLMError.badReply }
                if attempt >= 2 {
                    let half = lines.count / 2
                    return try await request(Array(lines[..<half]), provider: provider, target: target,
                                             characters: characters)
                        + request(Array(lines[half...]), provider: provider, target: target, characters: characters)
                }
            } catch LLMError.http(let status, let message) where [429, 500, 502, 503, 504].contains(status) {
                // Limit za minutu nebo přetížený model: počká a zkusí znovu.
                guard attempt < 5 else { throw LLMError.http(status, message) }
                try await Task.sleep(for: .seconds(status == 429 ? 20 * attempt : 4 * attempt))
            }
        }
    }

    /// Jeden požadavek na API; vrací text odpovědi modelu.
    static func send(system: String, user: String, provider: Provider, model: String, key: String) async throws -> String {
        var request: URLRequest
        let body: [String: Any]
        switch provider {
        case .gemini:
            let escaped = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
            request = URLRequest(url: URL(string:
                "https://generativelanguage.googleapis.com/v1beta/models/\(escaped):generateContent")!)
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            body = [
                "systemInstruction": ["parts": [["text": system]]],
                "contents": [["role": "user", "parts": [["text": user]]]],
                "generationConfig": ["responseMimeType": "application/json"],
            ]
        case .openai:
            request = URLRequest(url: URL(string: "https://api.openai.com/v1/chat/completions")!)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            var payload: [String: Any] = [
                "model": model,
                "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
                "response_format": ["type": "json_object"],
            ]
            // Přemýšlející modely (GPT-5 a novější, o-řada): na překlad stačí nízké úsilí, je rychlejší.
            let id = model.lowercased()
            if id.hasPrefix("gpt-5") && !id.contains("chat") || id.hasPrefix("gpt-6") || id.hasPrefix("o3")
                || id.hasPrefix("o4") {
                payload["reasoning_effort"] = "low"
            }
            body = payload
        }
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard status == 200, let json else {
            let message = ((json?["error"] as? [String: Any])?["message"] as? String)
                ?? String(decoding: data.prefix(200), as: UTF8.self)
            throw LLMError.http(status, message)
        }
        switch provider {
        case .gemini:
            let parts = ((json["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any])?["parts"]
                as? [[String: Any]] ?? []
            // U přemýšlejících modelů jsou v odpovědi i části s myšlenkami („thought“), ty se vynechají.
            let text = parts.filter { $0["thought"] as? Bool != true }.compactMap { $0["text"] as? String }.joined()
            guard !text.isEmpty else { throw LLMError.badReply }
            return text
        case .openai:
            guard let text = ((json["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"]
                as? String else { throw LLMError.badReply }
            return text
        }
    }

    /// Ověří klíč a model krátkým překladem.
    static func check(provider: Provider, key: String, model: String) async throws -> String {
        var attempt = 0
        var reply = ""
        while true {
            attempt += 1
            do {
                reply = try await send(system: LLMPrompt.system(target: "cs"),
                                       user: LLMPrompt.user(lines: ["Hello, how are you?"], previous: [], characters: []),
                                       provider: provider, model: model, key: key)
                break
            } catch LLMError.http(let status, let message) where [500, 502, 503, 504].contains(status) {
                // Přetížený model bývá jen chvilku.
                guard attempt < 3 else { throw LLMError.http(status, message) }
                try await Task.sleep(for: .seconds(2 * attempt))
            }
        }
        guard let line = LLMPrompt.parse(reply, count: 1)?.first else { throw LLMError.badReply }
        return line
    }
}
