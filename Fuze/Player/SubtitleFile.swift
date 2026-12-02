import Foundation

/// Načtení celého souboru titulků (SRT, WebVTT, ASS/SSA) kvůli předpřekladu.
/// Text titulků se upraví stejně jako text z mpv (`SubtitleText.normalize`), takže překlady
/// se dají najít podle textu, který mpv právě ukazuje.
enum SubtitleFile {
    static func parse(_ data: Data, fileExtension: String = "") -> [SubtitleCue] {
        let text = decode(data)
        let ext = fileExtension.lowercased()
        let cues: [SubtitleCue]
        if ext == "ass" || ext == "ssa" || text.contains("[Events]") {
            cues = parseASS(text)
        } else {
            // SRT a WebVTT mají stejnou stavbu bloků; WebVTT jen jinou hlavičku a tečku v čase.
            cues = parseBlocks(text)
        }
        return cues.sorted { $0.start < $1.start }
    }

    /// UTF-8 (i s BOM), UTF-16 s BOM, jinak Windows-1252 (starší anglické titulky).
    static func decode(_ data: Data) -> String {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16) ?? ""
        }
        var bytes = data
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        if let text = String(data: bytes, encoding: .utf8) { return text }
        return String(data: bytes, encoding: .windowsCP1252) ?? String(decoding: bytes, as: UTF8.self)
    }

    // MARK: SRT, WebVTT

    private static func parseBlocks(_ text: String) -> [SubtitleCue] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var cues: [SubtitleCue] = []
        for block in normalized.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard let timing = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[timing].components(separatedBy: "-->")
            guard parts.count == 2, let start = time(parts[0]),
                  let end = time(parts[1].split(separator: " ", omittingEmptySubsequences: true).first.map(String.init) ?? "")
            else { continue }
            let body = SubtitleText.normalize(lines[(timing + 1)...].joined(separator: "\n"))
            guard !body.isEmpty else { continue }
            cues.append(SubtitleCue(text: body, start: start, end: max(end, start)))
        }
        return cues
    }

    /// „01:02:03,456“, „01:02:03.456“, „02:03.456“ (WebVTT bez hodin).
    static func time(_ raw: String) -> Double? {
        let value = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = value.split(separator: ":")
        guard (2...3).contains(parts.count) else { return nil }
        var seconds = 0.0
        for part in parts {
            guard let number = Double(part) else { return nil }
            seconds = seconds * 60 + number
        }
        return seconds
    }

    // MARK: ASS, SSA

    private static func parseASS(_ text: String) -> [SubtitleCue] {
        var format: [String] = []
        var inEvents = false
        var cues: [SubtitleCue] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inEvents = line.lowercased() == "[events]"
                continue
            }
            guard inEvents else { continue }
            if line.lowercased().hasPrefix("format:") {
                format = line.dropFirst("format:".count).split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                continue
            }
            guard line.lowercased().hasPrefix("dialogue:"), !format.isEmpty else { continue }
            // Text je poslední pole a smí obsahovat čárky.
            let fields = line.dropFirst("dialogue:".count)
                .split(separator: ",", maxSplits: format.count - 1, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count == format.count,
                  let startIndex = format.firstIndex(of: "start"), let endIndex = format.firstIndex(of: "end"),
                  let textIndex = format.firstIndex(of: "text"),
                  let start = time(fields[startIndex]), let end = time(fields[endIndex]) else { continue }
            // Kreslení (\p1) a prázdné řádky nejsou titulky.
            let raw = fields[textIndex]
            if raw.range(of: #"\\p[1-9]"#, options: .regularExpression) != nil { continue }
            let body = SubtitleText.normalize(raw)
            guard !body.isEmpty else { continue }
            cues.append(SubtitleCue(text: body, start: start, end: max(end, start)))
        }
        // Stejný čas a text (víc vrstev jednoho titulku) jen jednou.
        var seen = Set<String>()
        return cues.filter { seen.insert("\($0.start)|\($0.end)|\($0.text)").inserted }
    }
}
