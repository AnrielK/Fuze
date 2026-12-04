import Foundation

/// Překlad titulků jazykovým modelem přes API (Gemini, ChatGPT, Claude, OpenRouter) s vlastním klíčem.
/// Repliky se posílají po dávkách (jeden požadavek na desítky replik), takže se vejde i do
/// bezplatných limitů: dvouhodinový film je zhruba 15–30 požadavků.
actor LLMTranslator {
    static let shared = LLMTranslator()

    enum Provider: String, CaseIterable, Sendable {
        case gemini, openai, claude, openrouter

        var name: String {
            switch self {
            case .gemini: "Gemini"
            case .openai: "ChatGPT"
            case .claude: "Claude"
            case .openrouter: "OpenRouter"
            }
        }
        var keychainKey: String { rawValue + "Key" }
        var modelKey: String { "llmModel." + rawValue }
        /// Výchozí model; názvy se mění, v nastavení jde zadat jiný.
        var defaultModel: String {
            switch self {
            case .gemini: "gemini-3.6-flash"
            case .openai: "gpt-6-luna"
            case .claude: "claude-haiku-5-5"
            // Náhodný bezplatný model; pro stálou kvalitu je lepší zadat konkrétní (třeba google/gemini-…).
            case .openrouter: "openrouter/free"
            }
        }
        var keyURL: URL {
            switch self {
            case .gemini: URL(string: "https://aistudio.google.com/apikey")!
            case .openai: URL(string: "https://platform.openai.com/api-keys")!
            case .claude: URL(string: "https://platform.claude.com/settings/keys")!
            case .openrouter: URL(string: "https://openrouter.ai/settings/keys")!
            }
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
        /// Replika se právě překládá v jiném požadavku a živý překlad nečeká.
        case busy

        var isBusy: Bool {
            if case .busy = self { return true }
            return false
        }

        /// Chyba na straně služby (přetížení, limit), ne špatný klíč.
        var isTemporary: Bool {
            if case .http(let status, _) = self { return [429, 500, 502, 503, 504, 529].contains(status) }
            return false
        }

        var errorDescription: String? {
            switch self {
            case .noKey(let name): "Chybí API klíč pro \(name)."
            case .http(401, _), .http(403, _): "Neplatný API klíč nebo model není dostupný."
            case .http(429, let message): "Vyčerpaný limit nebo kredit (429): \(message)"
            case .http(503, _), .http(529, _): "Model je teď přetížený, zkus to za chvíli nebo jiný model."
            case .http(let status, let message): "Chyba \(status): \(message)"
            case .badReply: "Model vrátil odpověď v nečekaném tvaru."
            case .busy: "Replika se ještě překládá."
            }
        }
    }

    /// Velikost dávky (repliky na jeden požadavek).
    static let batchSize = 60

    /// Přeložené repliky (přesný text titulku → překlad) a posledních pár pro návaznost.
    private var memory: [String: String] = [:]
    private var recent: [(source: String, translation: String, who: String)] = []
    /// Repliky v rozběhnutých požadavcích a jejich počet.
    private var inFlight = Set<String>()
    private var running = 0
    static let maxRunning = 2
    /// Název filmu nebo dílu („Troja (2004)“): model pak zná postavy a vztahy mezi nimi.
    private var work = ""

    func cached(_ text: String) -> String? { memory[text] }

    func reset(work: String = "") {
        memory = [:]
        recent = []
        self.work = work
    }

    /// Přeloží repliku; spolu s ní pošle `upcoming` (další ještě nepřeložené repliky), aby se
    /// nemusel posílat požadavek na každou zvlášť.
    /// Živý překlad nečeká dlouho: po pár sekundách vzdá, ať se replika přeloží jinak (DeepL).
    func translate(_ text: String, upcoming: [String], provider: Provider, target: String,
                   characters: [(name: String, gender: Gender)]) async throws -> String {
        if let hit = memory[text] { return hit }
        _ = try await translate(batch: [text] + upcoming, provider: provider, target: target, characters: characters,
                                maxAttempts: 2, maxWait: 4)
        guard let result = memory[text] else { throw LLMError.badReply }
        return result
    }

    /// Přeloží repliky (už přeložené přeskočí) a vrátí překlady ve stejném pořadí.
    /// Najednou běží nejvýš dva požadavky (malá dávka nejbližších replik souběžně s velkou dopředu);
    /// repliky, které už jsou v jiném požadavku, se znovu neposílají, jen se na ně počká.
    @discardableResult
    func translate(batch texts: [String], provider: Provider, target: String,
                   characters: [(name: String, gender: Gender)], maxAttempts: Int = 5,
                   maxWait: Double = .infinity) async throws -> [String] {
        func missing() -> [String] { texts.filter { memory[$0] == nil && SubtitleText.hasLetters($0) } }
        var waited = 0.0
        func wait() async throws {
            try await Task.sleep(for: .milliseconds(100))
            waited += 0.1
            if waited > maxWait { throw LLMError.busy }
        }
        // Volné místo pro požadavek, nebo už jen čekání na repliky v jiném požadavku.
        while !missing().isEmpty, missing().allSatisfy({ inFlight.contains($0) }) || running >= Self.maxRunning {
            try await wait()
        }
        var seen = Set<String>()
        let pending = missing().filter { !inFlight.contains($0) && seen.insert($0).inserted }
        if !pending.isEmpty {
            running += 1
            inFlight.formUnion(pending)
            defer {
                running -= 1
                inFlight.subtract(pending)
            }
            for start in stride(from: 0, to: pending.count, by: Self.batchSize) {
                let chunk = Array(pending[start..<min(start + Self.batchSize, pending.count)])
                let results = try await request(chunk, provider: provider, target: target, characters: characters,
                                                maxAttempts: maxAttempts)
                for (source, line) in zip(chunk, results) {
                    memory[source] = line.text
                    recent.append((SubtitleText.flatten(source), SubtitleText.flatten(line.text), line.who))
                }
                recent = Array(recent.suffix(8))
            }
        }
        // Zbylé repliky překládá souběžný požadavek.
        while missing().contains(where: { inFlight.contains($0) }) {
            try await wait()
        }
        return texts.map { memory[$0] ?? $0 }
    }

    private func request(_ lines: [String], provider: Provider, target: String,
                         characters: [(name: String, gender: Gender)], maxAttempts: Int = 5) async throws -> [LLMPrompt.Line] {
        guard let key = provider.key else { throw LLMError.noKey(provider.name) }
        let system = LLMPrompt.system(target: target)
        let user = LLMPrompt.user(lines: lines, previous: recent, characters: characters, work: work)
        var attempt = 0
        while true {
            attempt += 1
            do {
                let reply = try await Self.send(system: system, user: user, provider: provider, model: provider.model,
                                                key: key)
                if let parsed = LLMPrompt.parseLines(reply, count: lines.count) { return parsed }
                // Nesedí počet řádků: menší dávku zvládne model spolehlivěji.
                guard lines.count > 1 else { throw LLMError.badReply }
                if attempt >= 2 {
                    let half = lines.count / 2
                    return try await request(Array(lines[..<half]), provider: provider, target: target,
                                             characters: characters)
                        + request(Array(lines[half...]), provider: provider, target: target, characters: characters)
                }
            } catch LLMError.http(let status, let message) where [429, 500, 502, 503, 504, 529].contains(status) {
                // Limit za minutu nebo přetížený model: počká a zkusí znovu.
                guard attempt < maxAttempts else { throw LLMError.http(status, message) }
                try await Task.sleep(for: .seconds(status == 429 ? 20 * attempt : 4 * attempt))
            }
        }
    }

    /// Jeden požadavek na API; vrací text odpovědi modelu.
    static func send(system: String, user: String, provider: Provider, model: String, key: String) async throws -> String {
        do {
            return try await send(system: system, user: user, provider: provider, model: model, key: key, thinking: true)
        } catch LLMError.http(400, let message) where provider == .gemini && message.lowercased().contains("think") {
            // Starší nebo jiný model nastavení přemýšlení nezná: znovu bez něj.
            return try await send(system: system, user: user, provider: provider, model: model, key: key, thinking: false)
        }
    }

    /// Nízké přemýšlení pro Gemini: na překlad titulků stačí, odpověď je rychlejší a levnější
    /// (přemýšlení se platí jako výstup). Gemini 3 má úrovně, 2.5 rozpočet tokenů.
    static func geminiThinking(model: String) -> [String: Any]? {
        let id = model.lowercased()
        if id.contains("gemini-2.5") { return ["thinkingBudget": id.contains("pro") ? 128 : 0] }
        if id.contains("gemini-2.0") || id.contains("gemini-1.") || id.contains("gemma") { return nil }
        return ["thinkingLevel": "low"]
    }

    private static func send(system: String, user: String, provider: Provider, model: String, key: String,
                             thinking: Bool) async throws -> String {
        var request: URLRequest
        let body: [String: Any]
        switch provider {
        case .gemini:
            let escaped = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
            request = URLRequest(url: URL(string:
                "https://generativelanguage.googleapis.com/v1beta/models/\(escaped):generateContent")!)
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            var config: [String: Any] = ["responseMimeType": "application/json"]
            if thinking, let level = geminiThinking(model: model) { config["thinkingConfig"] = level }
            body = [
                "systemInstruction": ["parts": [["text": system]]],
                "contents": [["role": "user", "parts": [["text": user]]]],
                "generationConfig": config,
            ]
        case .openai:
            // Responses API: nejnovější modely (GPT-6) jsou dělané hlavně pro ni.
            request = URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            var payload: [String: Any] = [
                "model": model,
                "instructions": system,
                "input": user,
                "text": ["format": ["type": "json_object"]],
            ]
            // Přemýšlející modely (GPT-5 a novější, o-řada): na překlad stačí nízké úsilí, je rychlejší.
            let id = model.lowercased()
            let classic = id.hasPrefix("gpt-4") || id.hasPrefix("gpt-3") || id.hasPrefix("chatgpt-4")
                || id.hasPrefix("gpt-5") && id.contains("chat")
            if !classic { payload["reasoning"] = ["effort": "low"] }
            body = payload
        case .claude:
            request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body = [
                "model": model,
                "max_tokens": 16_000,
                "system": system,
                "messages": [["role": "user", "content": user]],
            ]
        case .openrouter:
            // Rozhraní jako OpenAI Chat Completions; model ve tvaru „výrobce/model“.
            request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/chat/completions")!)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.setValue("https://github.com/AnrielK/Fuze", forHTTPHeaderField: "HTTP-Referer")
            request.setValue("Fuze", forHTTPHeaderField: "X-Title")
            body = [
                "model": model,
                "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
                // Modely, které JSON režim neumí, ho ignorují; odpověď se čte i z textu.
                "response_format": ["type": "json_object"],
                "reasoning": ["effort": "low"],
            ]
        }
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        // OpenRouter vrací chybu poskytovatele někdy i se stavem 200.
        if status == 200, let error = json?["error"] as? [String: Any] {
            throw LLMError.http(error["code"] as? Int ?? 502, error["message"] as? String ?? "chyba poskytovatele")
        }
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
            // output: [{type: reasoning…}, {type: message, content: [{type: output_text, text}]}]
            let items = json["output"] as? [[String: Any]] ?? []
            let text = items.filter { $0["type"] as? String == "message" }
                .flatMap { $0["content"] as? [[String: Any]] ?? [] }
                .filter { $0["type"] as? String == "output_text" }
                .compactMap { $0["text"] as? String }.joined()
            guard !text.isEmpty else { throw LLMError.badReply }
            return text
        case .claude:
            // content: [{type: text, text}] (případně i jiné bloky, ty se vynechají)
            let blocks = json["content"] as? [[String: Any]] ?? []
            let text = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
            guard !text.isEmpty else { throw LLMError.badReply }
            return text
        case .openrouter:
            // choices: [{message: {content: "…"}}]; obsah může být i pole částí.
            let message = (json["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]
            let content = message?["content"]
            let text = (content as? String)
                ?? (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined()
            guard !text.isEmpty else { throw LLMError.badReply }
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
            } catch LLMError.http(let status, let message) where [500, 502, 503, 504, 529].contains(status) {
                // Přetížený model bývá jen chvilku.
                guard attempt < 3 else { throw LLMError.http(status, message) }
                try await Task.sleep(for: .seconds(2 * attempt))
            }
        }
        guard let line = LLMPrompt.parse(reply, count: 1)?.first else { throw LLMError.badReply }
        return line
    }
}
