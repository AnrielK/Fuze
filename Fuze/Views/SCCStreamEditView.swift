import SwiftUI

// MARK: - Úprava streamu (převzato z iOS-SCC, StreamEditView)

/// Úprava uloženého streamu z nabídky „…“ → Upravit údaje.
///
/// Pracuje nad `StreamEditDocument` ze surového dokumentu (`GET /admin/api/streams/{id}`).
/// Ukládá `PATCH /admin/api/streams/{id}` jen se změněnými poli; server stopy znormalizuje
/// a přepočítá jazyky titulu. Název souboru a ident se needitují (podle nich se soubor hledá
/// u poskytovatele).
struct SCCStreamEditView: View {
    let streamID: String
    var onSaved: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var account = SCCAccount.shared
    @State private var loaded = false
    @State private var original = StreamEditDocument()
    @State private var doc = StreamEditDocument()
    @State private var isSaving = false
    @State private var alert: AlertPayload?

    private struct AlertPayload: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    private var isDirty: Bool { doc != original }

    var body: some View {
        Form {
            Group {
                if loaded {
                    fileSection
                    basicsSection
                    videoSection
                    audioSection
                    subtitlesSection
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .listRowBackground(SCCRowBackground())
        }
        .navigationTitle("Upravit stream")
        .navigationBarTitleDisplayMode(.inline)
        .formStyle(.grouped)
        .sccGlassForm()
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    Task { await save() }
                } label: {
                    Text("Uložit").font(.fuzeCardTitle).padding(.horizontal, 5)
                }
                .disabled(isSaving || !loaded || !isDirty)
            }
        }
        .overlay {
            if isSaving { ProgressView().controlSize(.large) }
        }
        .alert(item: $alert) {
            Alert(title: Text($0.title), message: Text($0.message), dismissButton: .default(Text("OK")))
        }
        .task { await load() }
    }

    // MARK: Sekce

    private var fileSection: some View {
        Section {
            if let name = doc.name {
                ReadOnlyRow("Název souboru", value: name, monospaced: true, stacked: true)
            }
            if let ident = doc.ident {
                ReadOnlyRow("Ident", value: ident, monospaced: true)
            }
            if doc.playCount > 0 {
                ReadOnlyRow("Přehráno", value: "\(doc.playCount)×")
            }
        } header: {
            Text("Soubor")
        } footer: {
            Text("Pole se zámkem se needitují. Podle názvu a identu se soubor hledá u poskytovatele.")
        }
    }

    private var basicsSection: some View {
        Section("Základní údaje") {
            Picker("Zdroj", selection: $doc.provider) {
                ForEach(providerOptions, id: \.self) { provider in
                    Text(Self.providerName(provider)).tag(provider)
                }
            }
            Picker("Stav", selection: $doc.validated) {
                Text("Ověřeno").tag(Bool?.some(true))
                Text("Chyba").tag(Bool?.some(false))
                if original.validated == nil {
                    Text("Čeká").tag(Bool?.none)
                }
            }
            LabeledField("Velikost (GB)", text: $doc.sizeGB, placeholder: "4.58", keyboard: .decimalPad)
        }
    }

    private var videoSection: some View {
        Section {
            Picker("Kvalita", selection: qualityBinding) {
                ForEach(StreamEditDocument.qualityPresets, id: \.label) { preset in
                    Text(preset.label).tag(preset.label)
                }
                Text("Vlastní").tag("")
            }
            HStack(spacing: 12) {
                LabeledField("Šířka", text: $doc.video.width, placeholder: "1920", keyboard: .numberPad)
                LabeledField("Výška", text: $doc.video.height, placeholder: "1080", keyboard: .numberPad)
            }
            SuggestField(label: "Kodek", text: $doc.video.codec, placeholder: "H264",
                         options: StreamEditDocument.videoCodecs)
            SuggestField(label: "HDR", text: $doc.video.hdr, placeholder: "Bez HDR",
                         options: StreamEditDocument.hdrFormats)
            LabeledField("Délka", text: $doc.video.duration, placeholder: "1:39:00")
            LabeledField("Snímků za sekundu", text: $doc.video.fps, placeholder: "23.976", keyboard: .decimalPad)
            Toggle("3D", isOn: $doc.video.is3D)
        } header: {
            Text("Obraz")
        } footer: {
            Text("Kvalita (4K, 1080p…) se počítá z rozměrů obrazu. Délka jde zadat jako 1:39:00, 99:00 nebo v sekundách.")
        }
    }

    private var audioSection: some View {
        Section {
            ForEach($doc.audio) { $track in
                NavigationLink {
                    SCCAudioTrackEditor(track: $track)
                } label: {
                    trackLabel(language: track.language, details: [track.codec, channelLabel(track.channels)])
                }
            }
            .onDelete { doc.audio.remove(atOffsets: $0) }
            .onMove { doc.audio.move(fromOffsets: $0, toOffset: $1) }

            Menu {
                ForEach(["cs", "sk", "en"], id: \.self) { code in
                    Button(Self.languageName(code)) { addAudio(code) }
                }
                Button("Jiný jazyk…") { addAudio("") }
            } label: {
                Label("Přidat zvukovou stopu", systemImage: "plus")
            }
        } header: {
            Text("Zvukové stopy")
        } footer: {
            Text("Podle stop se titulu počítají jazyky (CZ, SK, EN). Smazat jde přejetím doleva.")
        }
    }

    private var subtitlesSection: some View {
        Section {
            ForEach($doc.subtitles) { $track in
                HStack(spacing: 12) {
                    SuggestField(label: "Jazyk", text: $track.language, placeholder: "cs",
                                 options: StreamEditDocument.languages, showsLabel: false)
                    Toggle("Vynucené", isOn: $track.forced)
                        .fixedSize()
                        .font(.callout)
                }
            }
            .onDelete { doc.subtitles.remove(atOffsets: $0) }

            Button {
                doc.subtitles.append(StreamEditDocument.SubtitleTrack(language: "cs"))
            } label: {
                Label("Přidat titulky", systemImage: "plus")
            }
        } header: {
            Text("Titulky")
        }
    }

    // MARK: Pomocné

    static func providerName(_ provider: String) -> String {
        ["webshare": "Webshare", "fastshare": "Fastshare", "hellspy": "Hellspy"][provider] ?? provider.capitalized
    }

    static func languageName(_ code: String) -> String {
        switch code.lowercased() {
        case "cs", "cz", "cze", "ces": "Čeština"
        case "sk", "slk", "slo": "Slovenština"
        case "en", "eng": "Angličtina"
        case "de", "ger", "deu": "Němčina"
        case "fr", "fre", "fra": "Francouzština"
        case "es", "spa": "Španělština"
        case "it", "ita": "Italština"
        case "pl", "pol": "Polština"
        case "hu", "hun": "Maďarština"
        case "ru", "rus": "Ruština"
        default: code.uppercased()
        }
    }

    private var providerOptions: [String] {
        var list = StreamEditDocument.providers
        if !doc.provider.isEmpty && !list.contains(doc.provider) { list.append(doc.provider) }
        return list
    }

    /// Výběr kvality přepíše šířku a výšku; jiné rozměry ukazují „Vlastní“.
    private var qualityBinding: Binding<String> {
        Binding(
            get: {
                StreamEditDocument.qualityPresets.first {
                    String($0.width) == doc.video.width && String($0.height) == doc.video.height
                }?.label ?? ""
            },
            set: { label in
                guard let preset = StreamEditDocument.qualityPresets.first(where: { $0.label == label }) else { return }
                doc.video.width = String(preset.width)
                doc.video.height = String(preset.height)
            })
    }

    private func trackLabel(language: String, details: [String?]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(language.isEmpty ? "(bez jazyka)" : Self.languageName(language))
            let rest = details.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            if !rest.isEmpty {
                Text(rest).font(.fuzeMeta).foregroundStyle(.secondary)
            }
        }
    }

    private func channelLabel(_ value: String) -> String? {
        StreamEditDocument.channelOptions.first { $0.value == value }?.label ?? (value.isEmpty ? nil : value + " ch")
    }

    private func addAudio(_ code: String) {
        // Nová stopa převezme kodek a kanály první (dabing ke stejnému souboru).
        let template = doc.audio.first
        doc.audio.append(StreamEditDocument.AudioTrack(language: code, codec: template?.codec ?? "",
                                                       channels: template?.channels ?? ""))
    }

    // MARK: Načtení a uložení

    private func load() async {
        guard !loaded else { return }
        do {
            let raw = try await account.send("/admin/api/streams/\(streamID)")
            let parsed = StreamEditDocument(raw: raw)
            original = parsed
            doc = parsed
            loaded = true
        } catch {
            alert = AlertPayload(title: "Chyba", message: error.localizedDescription)
        }
    }

    private func save() async {
        if let problem = doc.validationError {
            alert = AlertPayload(title: "Zkontroluj údaje", message: problem)
            return
        }
        let fields = doc.changes(from: original)
        guard !fields.isEmpty else { dismiss(); return }
        isSaving = true
        defer { isSaving = false }
        do {
            try await account.updateStream(streamID, fields: fields)
            onSaved()
            dismiss()
        } catch {
            alert = AlertPayload(title: "Nepovedlo se uložit", message: error.localizedDescription)
        }
    }
}

// MARK: - Detail zvukové stopy

private struct SCCAudioTrackEditor: View {
    @Binding var track: StreamEditDocument.AudioTrack

    var body: some View {
        Form {
            Group {
                Section {
                    SuggestField(label: "Jazyk", text: $track.language, placeholder: "cs",
                                 options: StreamEditDocument.languages)
                } footer: {
                    Text("Dvoupísmenný kód – cs, sk, en. „CZ“ se uloží jako cs.")
                }
                Section {
                    SuggestField(label: "Kodek", text: $track.codec, placeholder: "AC3",
                                 options: StreamEditDocument.audioCodecs)
                    Picker("Kanály", selection: $track.channels) {
                        Text("Neznámé").tag("")
                        ForEach(StreamEditDocument.channelOptions, id: \.value) { option in
                            Text(option.label).tag(option.value)
                        }
                        if !track.channels.isEmpty,
                           !StreamEditDocument.channelOptions.contains(where: { $0.value == track.channels }) {
                            Text(track.channels).tag(track.channels)
                        }
                    }
                } header: {
                    Text("Formát")
                }
            }
            .listRowBackground(SCCRowBackground())
        }
        .formStyle(.grouped)
        .sccGlassForm()
        .navigationTitle(track.language.isEmpty ? "Zvuková stopa" : SCCStreamEditView.languageName(track.language))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Pole s nabídkou hodnot

/// Textové pole s nabídkou běžných hodnot vedle; hodnota zůstává volná.
private struct SuggestField: View {
    let label: String
    @Binding var text: String
    var placeholder: String = ""
    let options: [String]
    var showsLabel = true

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showsLabel {
                Text(label).font(.fuzeMeta).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                TextField(placeholder.isEmpty ? label : placeholder, text: $text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Menu {
                    ForEach(options, id: \.self) { option in
                        Button(option) { text = option }
                    }
                    if !text.isEmpty {
                        Divider()
                        Button("Vymazat", role: .destructive) { text = "" }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(.rect)
                }
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                .accessibilityLabel("\(label) – nabídka")
            }
        }
        .padding(.vertical, 1)
    }
}


/// Editovatelný obraz Mongo dokumentu streamu (`GET /admin/api/streams/{id}`). Převzato z iOS-SCC.
///
/// Vzniká ze **surového** JSONu, ne ze `Stream` — ten je zploštělý pro řádek
/// seznamu: ze zvukových stop drží jen jazyky a kodek první z nich, takže
/// přes něj by se další stopy nedaly upravit ani přidat.
///
/// **Co se needituje:** `name` (název souboru), `ident`, `media_id`,
/// `download_url` a `date_added`. Podle identu se stream hledá u providera
/// a název je to, co provider vrátil — přepsat je by znamenalo stream
/// odpojit od souboru, ke kterému patří.
///
/// **Jak se ukládá:** `PATCH /admin/api/streams/{id}` s poli, která se změnila.
/// Stopy (`video`, `audio`, `subtitles`) se posílají celé — server je přepíše
/// a přepočítá z nich jazyky titulu. Každá stopa si drží původní slovník, do
/// kterého se editace jen vmergují, takže klíče, o kterých model neví
/// (`aspect`, `src`…), se při uložení neztratí.
struct StreamEditDocument: Equatable {

    // MARK: - Jen pro čtení

    var id = ""
    var name: String?
    var ident: String?
    var dateAdded: String?
    var playCount = 0

    // MARK: - Editovatelné

    var provider = ""
    var validated: Bool?
    /// Velikost v GB (desetinná tečka i čárka). Bajty se dopočítají při uložení.
    var sizeGB = ""
    var video = VideoTrack()
    var audio: [AudioTrack] = []
    var subtitles: [SubtitleTrack] = []

    /// Video stopy za první — v praxi nebývají, ale nesmí se ztratit.
    var extraVideo: [[String: Any]] = []
    /// Velikost tak, jak ležela, aby nezměněné pole neposílalo zaokrouhlené bajty.
    private var originalSizeBytes: Int?

    // MARK: - Podtypy

    struct VideoTrack: Equatable {
        var width = ""
        var height = ""
        var codec = ""
        var hdr = ""
        /// Délka jako „1:39:00" (lze zadat i jen sekundy).
        var duration = ""
        var fps = ""
        var is3D = false
        var raw: [String: Any] = [:]

        static func == (l: VideoTrack, r: VideoTrack) -> Bool {
            l.width == r.width && l.height == r.height && l.codec == r.codec
                && l.hdr == r.hdr && l.duration == r.duration && l.fps == r.fps
                && l.is3D == r.is3D
        }

        var isEmpty: Bool {
            raw.isEmpty && width.isEmpty && height.isEmpty && codec.isEmpty
                && hdr.isEmpty && duration.isEmpty && fps.isEmpty && !is3D
        }
    }

    struct AudioTrack: Identifiable, Equatable {
        var id = UUID()
        var language = ""
        var codec = ""
        /// Počet kanálů tak, jak ho ukládá import („2", „6", „8").
        var channels = ""
        var raw: [String: Any] = [:]

        static func == (l: AudioTrack, r: AudioTrack) -> Bool {
            l.id == r.id && l.language == r.language && l.codec == r.codec
                && l.channels == r.channels
        }
    }

    struct SubtitleTrack: Identifiable, Equatable {
        var id = UUID()
        var language = ""
        var forced = false
        var raw: [String: Any] = [:]

        static func == (l: SubtitleTrack, r: SubtitleTrack) -> Bool {
            l.id == r.id && l.language == r.language && l.forced == r.forced
        }
    }

    static func == (l: StreamEditDocument, r: StreamEditDocument) -> Bool {
        l.id == r.id && l.provider == r.provider && l.validated == r.validated
            && l.sizeGB == r.sizeGB && l.video == r.video && l.audio == r.audio
            && l.subtitles == r.subtitles
    }

    // MARK: - Nabídky

    static let providers = ["webshare", "fastshare", "hellspy"]
    static let videoCodecs = ["H264", "HEVC", "AV1", "VP9", "MPEG4"]
    static let hdrFormats = ["HDR", "HDR10", "HDR10+", "DV", "HLG"]
    static let audioCodecs = ["AAC", "AC3", "EAC3", "DTS", "TRUEHD", "FLAC", "MP3", "OPUS"]
    static let languages = ["cs", "sk", "en", "de", "fr", "es", "it", "pl", "hu", "ru"]
    /// Počet kanálů → popisek, jak ho ukazuje řádek streamu.
    struct ChannelOption: Hashable { var value: String; var label: String }
    static let channelOptions: [ChannelOption] = [
        .init(value: "1", label: "1.0"), .init(value: "2", label: "2.0"),
        .init(value: "3", label: "2.1"), .init(value: "6", label: "5.1"),
        .init(value: "7", label: "6.1"), .init(value: "8", label: "7.1"),
    ]

    /// Kvalita = rozměry obrazu. Rozlišení se v aplikaci počítá z nich.
    struct QualityPreset: Hashable { var label: String; var width: Int; var height: Int }
    static let qualityPresets: [QualityPreset] = [
        .init(label: "4K", width: 3840, height: 2160),
        .init(label: "1080p", width: 1920, height: 1080),
        .init(label: "720p", width: 1280, height: 720),
        .init(label: "576p", width: 1024, height: 576),
        .init(label: "480p", width: 854, height: 480),
    ]

    // MARK: - Načtení

    init() {}

    init(raw: [String: Any]) {
        id = Self.string(raw["_id"])
        name = Self.optional(raw["name"]) ?? Self.optional(raw["filename"])
        ident = Self.optional(raw["ident"])
        dateAdded = Self.optional(raw["date_added"])
        playCount = Self.int(raw["play_count"]) ?? 0

        provider = Self.string(raw["provider"])
        validated = raw["validated"] as? Bool
        originalSizeBytes = Self.int(raw["size"])
        sizeGB = originalSizeBytes.map(Self.gbString) ?? ""

        let videos = (raw["video"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
        if let v = videos.first {
            video = VideoTrack(
                width: Self.string(v["width"]),
                height: Self.string(v["height"]),
                codec: Self.string(v["codec"]),
                hdr: Self.hdrString(v["hdr"]),
                duration: Self.int(v["duration"]).map(Self.clock) ?? "",
                fps: Self.string(v["fps"]),
                is3D: (v["3d"] as? Bool) ?? false,
                raw: v)
        }
        extraVideo = Array(videos.dropFirst())

        audio = ((raw["audio"] as? [Any]) ?? []).compactMap { $0 as? [String: Any] }.map {
            AudioTrack(language: Self.string($0["language"]),
                       codec: Self.string($0["codec"]),
                       channels: Self.string($0["channels"]),
                       raw: $0)
        }
        subtitles = ((raw["subtitles"] as? [Any]) ?? []).compactMap { $0 as? [String: Any] }.map {
            SubtitleTrack(language: Self.string($0["language"]),
                          forced: ($0["forced"] as? Bool) ?? false,
                          raw: $0)
        }
    }

    // MARK: - Kontrola a uložení

    /// Text chyby, nebo `nil`, když se dá uložit.
    var validationError: String? {
        if !sizeGB.isEmpty && Self.double(sizeGB) == nil {
            return "Velikost musí být číslo v GB, třeba 4.58."
        }
        for (label, value) in [("Šířka", video.width), ("Výška", video.height)]
        where !value.isEmpty && Int(value.trimmingCharacters(in: .whitespaces)) == nil {
            return "\(label) obrazu musí být celé číslo."
        }
        if !video.duration.isEmpty && Self.seconds(video.duration) == nil {
            return "Délka musí být ve tvaru 1:39:00, 99:00 nebo v sekundách."
        }
        if !video.fps.isEmpty && Self.double(video.fps) == nil {
            return "Snímková frekvence musí být číslo, třeba 23.976."
        }
        if audio.contains(where: { $0.language.trimmingCharacters(in: .whitespaces).isEmpty
                                   && $0.codec.isEmpty && $0.channels.isEmpty }) {
            return "Zvuková stopa nemá vyplněné nic — doplň jazyk, nebo ji smaž."
        }
        return nil
    }

    /// Tělo PATCHe — jen pole, která se proti `original` změnila.
    func changes(from original: StreamEditDocument) -> [String: Any] {
        var out: [String: Any] = [:]
        if provider != original.provider { out["provider"] = provider }
        if validated != original.validated, let validated { out["validated"] = validated }
        if sizeGB != original.sizeGB {
            out["size"] = orNull(Self.double(sizeGB).map { Int(($0 * 1e9).rounded()) })
        }
        if video != original.video {
            var list: [[String: Any]] = []
            if let first = video.merged { list.append(first) }
            out["video"] = list + extraVideo
        }
        if audio != original.audio { out["audio"] = audio.map(\.merged) }
        if subtitles != original.subtitles { out["subtitles"] = subtitles.map(\.merged) }
        return out
    }

    // MARK: - Převody

    static func gbString(_ bytes: Int) -> String {
        String(format: "%.2f", Double(bytes) / 1e9)
    }

    /// Sekundy → „1:39:00" / „42:10".
    static func clock(_ seconds: Int) -> String {
        let h = seconds / 3600, m = (seconds % 3600) / 60, s = seconds % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// „1:39:00", „99:00" i „5940" → sekundy.
    static func seconds(_ text: String) -> Int? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard (1...3).contains(parts.count) else { return nil }
        var total = 0
        for part in parts {
            guard let n = Int(part), n >= 0 else { return nil }
            total = total * 60 + n
        }
        return total
    }

    static func double(_ text: String) -> Double? {
        Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
    }

    private static func hdrString(_ any: Any?) -> String {
        // Starší importy ukládaly `hdr: true/false` místo názvu formátu.
        if let n = any as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
            return n.boolValue ? "HDR" : ""
        }
        return string(any)
    }

    fileprivate static func string(_ any: Any?) -> String {
        optional(any) ?? ""
    }

    /// Mongo vrací čísla i stringy podle toho, odkud dokument přišel.
    fileprivate static func optional(_ any: Any?) -> String? {
        switch any {
        case let s as String: return s.isEmpty ? nil : s
        case let n as NSNumber:
            let d = n.doubleValue
            return d == d.rounded() ? String(Int(d)) : n.stringValue
        default: return nil
        }
    }

    fileprivate static func int(_ any: Any?) -> Int? {
        optional(any).flatMap { Double($0) }.map { Int($0) }
    }
}

// MARK: - Skládání zpět do dokumentu

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Prázdný text → JSON `null`, jinak oříznutý text.
    var orNull: Any { trimmed.isEmpty ? NSNull() as Any : trimmed as Any }
}

/// `nil` → JSON `null` (`JSONSerialization` neumí Optional).
private func orNull(_ value: Any?) -> Any {
    value ?? NSNull()
}

extension StreamEditDocument.VideoTrack {
    /// Původní slovník + přepsané hodnoty. `nil`, když stopa nikdy nebyla
    /// a nic se do ní nevyplnilo.
    var merged: [String: Any]? {
        if isEmpty { return nil }
        var d = raw
        let w = Int(width.trimmed), h = Int(height.trimmed)
        d["width"] = orNull(w)
        d["height"] = orNull(h)
        if let w, let h, h > 0 {
            d["aspect"] = (Double(w) / Double(h) * 100).rounded() / 100
        }
        d["codec"] = codec.orNull
        d["hdr"] = hdr.orNull
        d["duration"] = orNull(StreamEditDocument.seconds(duration))
        if let f = StreamEditDocument.double(fps) {
            d["fps"] = f
        } else {
            d.removeValue(forKey: "fps")
        }
        d["3d"] = is3D
        return d
    }
}

extension StreamEditDocument.AudioTrack {
    var merged: [String: Any] {
        var d = raw
        d["language"] = language.lowercased().orNull
        d["codec"] = codec.orNull
        d["channels"] = channels.orNull
        return d
    }
}

extension StreamEditDocument.SubtitleTrack {
    var merged: [String: Any] {
        var d = raw
        d["language"] = language.lowercased().orNull
        d["forced"] = forced
        if d["src"] == nil { d["src"] = NSNull() }
        return d
    }
}
