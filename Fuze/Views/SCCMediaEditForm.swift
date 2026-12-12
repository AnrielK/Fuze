import SwiftUI

/// Editor celého dokumentu média přes `PATCH /api/media/:id/full { set, unset }`.
///
/// Pracuje nad `MediaEditDocument`, který vzniká ze surového JSONu — ne
/// z `MediaDetail`. Ten je zploštělý pro zobrazení a z `i18n_info_labels` nechá
/// jen jeden titul a jeden popis; přes něj by šel editovat zlomek dokumentu.
///
/// Ukládají se jen změněná pole. Prázdné pole znamená `$unset`, ne uloženou
/// prázdnou hodnotu — jinak by v dokumentu zůstávaly `""`, které se chovají
/// jinak než chybějící klíč (třeba při dědění `inherited.*` od rodiče).
///
/// Sekce se skládají podle typu: sezóna má číslo sezóny, epizoda navíc číslo
/// epizody, film nemá stav seriálu. Struktura stromu (`parent_id`, `root_parent`,
/// `mediatype`) se needituje vůbec — je jen k nahlédnutí dole.
struct MediaEditView: View {
    let mediaId: String
    /// Fuze: po uložení obnovit katalogy.
    var onSaved: () -> Void = {}
    /// Fuze: otevřeno jako samostatné okno → tlačítko Zavřít.
    var showsClose = false

    @Environment(\.dismiss) private var dismiss
    private let compact = true

    @State private var loaded = false
    @State private var original = MediaEditDocument()
    @State private var doc = MediaEditDocument()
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
                identitySection
                titlesSection
                basicsSection
                if doc.showsSeason || doc.showsEpisode { placementSection }
                if !doc.dateFields.isEmpty { datesSection }
                if doc.showsLength { lengthSection }
                if doc.showsCrew { crewSection }
                if doc.showsOrigin { originSection }
                ratingsSection
                castSection
                if doc.showsClassification { thematicSection }
                servicesSection
                readOnlySection
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
            .listRowBackground(SCCRowBackground())
        }
        .navigationTitle("Spravovat")
        .navigationBarTitleDisplayMode(.inline)
        // iPad a Mac: černé pozadí jako ostatní obrazovky a vlastní hlavička
        // se zpět vlevo a Uložit vpravo místo položky v liště okna.
        .formStyle(.grouped)
        .sccGlassForm()
        .toolbar {
            if showsClose {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Zavřít", systemImage: "xmark") { dismiss() }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                saveToolbarButton
            }
        }
        .overlay {
            if isSaving { ProgressView().controlSize(.large) }
        }
        .alert(item: $alert) {
            Alert(title: Text($0.title),
                  message: Text($0.message),
                  dismissButton: .default(Text("OK")))
        }
        .task { await load() }
    }

    private var saveToolbarButton: some View {
        Button {
            Task { await save() }
        } label: {
            // Stejný tvar jako „Přidat N" a „Hotovo": `subheadline`,
            // polotučné, odsazení **uvnitř** popisku.
            Text("Uložit")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 5)
        }
        .disabled(isSaving || !loaded || !isDirty)
    }

    // MARK: - Sekce

    private var identitySection: some View {
        Section {
            ReadOnlyRow("Typ", value: doc.type.label)
            if let count = doc.childrenCount, doc.showsChildren {
                ReadOnlyRow(doc.type == .tvshow ? "Sezón" : "Epizod", value: String(count))
            }
            if let streams = doc.streamCount {
                ReadOnlyRow("Streamů", value: String(streams))
            }
        } footer: {
            Text("Typ a zařazení ve stromu se tu needitují — drží pohromadě vazbu "
                 + "seriál → sezóna → epizoda.")
        }
    }

    private var titlesSection: some View {
        Section {
            ForEach($doc.translations) { $translation in
                NavigationLink {
                    TranslationEditor(translation: $translation)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(translation.title.isEmpty ? "(bez názvu)" : translation.title)
                            .lineLimit(1)
                        Text(subtitle(for: translation))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .onDelete { doc.translations.remove(atOffsets: $0) }
            .onMove { doc.translations.move(fromOffsets: $0, toOffset: $1) }

            Menu {
                ForEach(["cs", "sk", "en"], id: \.self) { code in
                    Button(languageLabel(code)) { addTranslation(code) }
                }
                Button("Jiný jazyk…") { addTranslation("") }
            } label: {
                Label("Přidat jazyk", systemImage: "plus")
            }
        } header: {
            Text("Názvy a popisy")
        } footer: {
            Text("Katalog bere češtinu, jinak první jazyk s vyplněným názvem. "
                 + "Obrázky se hledají napříč jazyky, takže stačí vyplnit je u jednoho.")
        }
    }

    private var basicsSection: some View {
        Section("Základní údaje") {
            LabeledField("Původní název", text: $doc.originaltitle)
            LabeledField("Rok", text: $doc.year, keyboard: .numberPad)
            if doc.showsClassification {
                LabeledField("Věkové hodnocení", text: $doc.mpaa,
                             autocapitalization: .characters)
            }
            if doc.showsStatus {
                LabeledField("Stav", text: $doc.status, placeholder: "Ended")
            }
            if doc.showsClassification {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Žánry").font(.caption).foregroundStyle(.secondary)
                    TextField("Sci-Fi, Drama", text: $doc.genre, axis: .vertical)
                        .lineLimit(1...4)
                }
                .padding(.vertical, 1)
            }
        }
    }

    private var placementSection: some View {
        Section {
            if doc.showsSeason {
                LabeledField("Sezóna", text: $doc.season, keyboard: .numberPad)
            }
            if doc.showsEpisode {
                LabeledField("Epizoda", text: $doc.episode, keyboard: .numberPad)
            }
        } header: {
            Text("Zařazení")
        } footer: {
            Text("Čísla se používají při párování streamů (S01E03). Změna se "
                 + "nepropíše do rodiče — ten si drží vlastní children_count.")
        }
    }

    private var datesSection: some View {
        Section {
            ForEach(doc.dateFields) { field in
                // Binding se skládá ručně — `Binding` umí dynamic member lookup
                // jen přes keypath, na vlastní subscript nedosáhne.
                LabeledField(
                    field.path,
                    text: Binding(
                        get: { doc[dateField: field.path] },
                        set: { doc[dateField: field.path] = $0 }),
                    placeholder: "2024-05-01")
            }
        } header: {
            Text("Data vydání")
        } footer: {
            Text(datesFooter)
        }
    }

    /// Ostatní datová pole v dokumentu zůstávají, jen se needitují — proto to
    /// stojí za zmínku, ať to nevypadá, že se mazala.
    private var datesFooter: String {
        switch doc.type {
        case .movie:   return "Formát YYYY-MM-DD."
        case .tvshow:  return "premiered je začátek seriálu, first_aired první odvysílaná epizoda. Formát YYYY-MM-DD."
        case .season:  return "Datum začátku sezóny. Formát YYYY-MM-DD."
        case .episode: return "aired má přednost před air_date. Formát YYYY-MM-DD."
        case .unknown: return "Formát YYYY-MM-DD."
        }
    }

    private var lengthSection: some View {
        Section {
            LabeledField("Délka v sekundách", text: $doc.durationSec, keyboard: .numberPad)
        } header: {
            Text("Délka")
        } footer: {
            Text("Ukládá se do info_labels.duration. Pole runtime v minutách "
                 + "se needituje — v detailu se stejně používá duration.")
        }
    }

    private var originSection: some View {
        Section {
            LabeledField("Země", text: $doc.country, placeholder: "US, CZ",
                         autocapitalization: .characters)
            LabeledField("Původní jazyk", text: $doc.originalLanguage, placeholder: "en")
        } header: {
            Text("Původ")
        } footer: {
            Text("Sezóny a epizody si obojí berou odsud přes inherited.*. "
                 + "Hodnoty odděl čárkou.")
        }
    }

    private var crewSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Režisér").font(.caption).foregroundStyle(.secondary)
                TextField("Jon Watts", text: $doc.director, axis: .vertical)
                    .lineLimit(1...3)
            }
            .padding(.vertical, 1)

            VStack(alignment: .leading, spacing: 4) {
                Text("Scénárista").font(.caption).foregroundStyle(.secondary)
                TextField("Chris McKenna, Erik Sommers", text: $doc.writer, axis: .vertical)
                    .lineLimit(1...4)
            }
            .padding(.vertical, 1)
        } header: {
            Text("Štáb")
        } footer: {
            Text("Víc jmen odděl čárkou. Zobrazuje se v detailu nad popisem.")
        }
    }

    private var ratingsSection: some View {
        Section {
            ForEach($doc.ratings) { $entry in
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Zdroj (tmdb, trakt…)", text: $entry.source)
                        .fieldCapitalization(.never)
                        .autocorrectionDisabled()
                    HStack(spacing: 12) {
                        TextField("Hodnocení", text: $entry.rating)
                            .fieldKeyboard(.decimalPad)
                        Divider()
                        TextField("Hlasů", text: $entry.votes)
                            .fieldKeyboard(.numberPad)
                    }
                    .font(.callout)
                }
                .padding(.vertical, 2)
            }
            .onDelete { doc.ratings.remove(atOffsets: $0) }

            Menu {
                ForEach(MediaEditDocument.knownRatingSources, id: \.self) { source in
                    Button(source) { addRating(source) }
                }
                Button("Jiný zdroj…") { addRating("") }
            } label: {
                Label("Přidat hodnocení", systemImage: "plus")
            }
        } header: {
            Text("Hodnocení")
        } footer: {
            Text("Detail zobrazuje overall, jinak tmdb, jinak trakt. "
                 + "Záznam bez hodnoty i bez počtu hlasů se při uložení zahodí.")
        }
    }

    private var castSection: some View {
        Section {
            NavigationLink {
                Form {
            Group {
                    Section {
                        ForEach($doc.cast) { $member in
                            NavigationLink {
                                CastEditor(member: $member)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(member.name.isEmpty ? "(bez jména)" : member.name)
                                        .lineLimit(1)
                                    if !member.role.isEmpty {
                                        Text(member.role)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                        }
                        .onDelete { doc.cast.remove(atOffsets: $0) }
                        .onMove { doc.cast.move(fromOffsets: $0, toOffset: $1) }

                        Button {
                            doc.cast.append(MediaEditDocument.CastEntry(order: String(doc.cast.count)))
                        } label: {
                            Label("Přidat herce", systemImage: "plus")
                        }
                    } footer: {
                        Text("Pořadí v seznamu se ukládá do order. Záznam bez jména se zahodí.")
                    }
                }
            .listRowBackground(SCCRowBackground())
        }
                .sccGlassForm()
                .navigationTitle("Obsazení")
                .navigationBarTitleDisplayMode(.inline)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Obsazení")
                    Text(castSummary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }

    private var castSummary: String {
        let names = doc.cast.map(\.name).filter { !$0.isEmpty }
        guard !names.isEmpty else { return "žádní herci" }
        let count = names.count
        let word = count == 1 ? "herec" : count < 5 ? "herci" : "herců"
        return "\(count) \(word) · " + names.prefix(3).joined(separator: ", ")
    }

    private var thematicSection: some View {
        Section {
            NavigationLink {
                Form {
            Group {
                    Section {
                        ForEach(ThematicList.all) { list in
                            Toggle(isOn: thematicBinding(list.key)) {
                                Label(list.label, systemImage: list.symbol)
                            }
                        }
                    } footer: {
                        Text("V Kodi doplňku se zobrazí pod Tematickými seznamy. "
                             + "Sezónní seznamy (Vánoce, Podzim…) jsou vidět jen v jejich období.")
                    }
                }
            .listRowBackground(SCCRowBackground())
        }
                .sccGlassForm()
                .navigationTitle("Tematické seznamy")
                .navigationBarTitleDisplayMode(.inline)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tematické seznamy")
                    Text(thematicSummary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }

    private var thematicSummary: String {
        let on = ThematicList.all.filter { doc.tags.contains($0.key) }.map(\.label)
        return on.isEmpty ? "žádný" : on.joined(separator: ", ")
    }

    private func thematicBinding(_ key: String) -> Binding<Bool> {
        Binding(
            get: { doc.tags.contains(key) },
            set: { on in
                if on {
                    if !doc.tags.contains(key) { doc.tags.append(key) }
                } else {
                    doc.tags.removeAll { $0 == key }
                }
            })
    }

    private var servicesSection: some View {
        Section {
            LabeledField("TMDB ID", text: $doc.tmdbId, keyboard: .numberPad)
            LabeledField("ČSFD ID", text: $doc.csfdId, keyboard: .numberPad)
        } header: {
            Text("Externí služby")
        } footer: {
            Text("TMDB ID se používá při aktualizaci metadat z importu. "
                 + "Přepsat ho znamená napojit dokument na jiný titul.")
        }
    }

    private var readOnlySection: some View {
        Section {
            ReadOnlyRow("_id", value: doc.id)
            if let parent = doc.parentId {
                ReadOnlyRow("parent_id", value: parent)
            }
            if let root = doc.rootParent {
                ReadOnlyRow("root_parent", value: root)
            }
            if let status = doc.inheritedStatus {
                ReadOnlyRow("inherited.status", value: status)
            }
            if let country = doc.inheritedCountry {
                ReadOnlyRow("inherited.country", value: country)
            }
            if let lang = doc.inheritedLanguage {
                ReadOnlyRow("inherited.original_language", value: lang)
            }
        } header: {
            Text("Jen pro čtení")
        } footer: {
            Text("inherited.* počítá server z rodiče — měnit se má nahoře, "
                 + "u seriálu nebo sezóny. available_streams se přepočítá "
                 + "při každé změně streamů.")
        }
        .font(.caption)
    }

    // MARK: - Akce

    private func subtitle(for translation: MediaEditDocument.Translation) -> String {
        var text = languageLabel(translation.lang)
        if !translation.art.isEmpty { text += " · \(translation.art.count) obrázků" }
        return text
    }

    private func addTranslation(_ code: String) {
        doc.translations.append(MediaEditDocument.Translation(lang: code))
    }

    private func addRating(_ source: String) {
        doc.ratings.append(MediaEditDocument.RatingEntry(source: source))
    }

    private func languageLabel(_ code: String) -> String {
        switch code.lowercased() {
        case "cs": return "Čeština"
        case "sk": return "Slovenština"
        case "en": return "Angličtina"
        case "": return "(bez jazyka)"
        default: return code.uppercased()
        }
    }

    private func load() async {
        guard !loaded else { return }
        do {
            let raw = try await SCCAccount.shared.media(mediaId)
            let parsed = MediaEditDocument(raw: raw)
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

        let (set, unset) = doc.changes(from: original)
        guard !set.isEmpty || !unset.isEmpty else {
            alert = AlertPayload(title: "Beze změn", message: "Nic k uložení.")
            return
        }

        isSaving = true
        defer { isSaving = false }
        do {
            try await SCCAccount.shared.updateMedia(mediaId, set: set, unset: unset)
            onSaved()
            dismiss()
        } catch {
            let raw = error.localizedDescription
            let missingRoute = raw.range(
                of: "Cannot PATCH|Neznámá API routa|404",
                options: [.regularExpression, .caseInsensitive]) != nil
            alert = AlertPayload(
                title: "Chyba",
                message: missingRoute
                    ? "Backend endpoint /full chybí — nasaď úpravu routes/media.js"
                    : raw)
        }
    }
}

// MARK: - Detail jednoho překladu

private struct TranslationEditor: View {
    @Binding var translation: MediaEditDocument.Translation

    var body: some View {
        Form {
            Group {
            Section("Jazyk") {
                TextField("cs", text: $translation.lang)
                    .fieldCapitalization(.never)
                    .autocorrectionDisabled()
            }

            Section("Název") {
                TextField("Název", text: $translation.title, axis: .vertical)
                    .lineLimit(1...3)
            }

            Section("Popis") {
                TextField("Popis", text: $translation.plot, axis: .vertical)
                    .lineLimit(4...20)
            }

            Section {
                ForEach($translation.art) { $entry in
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("klíč", text: $entry.key)
                            .font(.caption.weight(.semibold))
                            .fieldCapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("https://…", text: $entry.url, axis: .vertical)
                            .lineLimit(1...3)
                            .font(.caption)
                            .fieldCapitalization(.never)
                            .autocorrectionDisabled()
                            .fieldKeyboard(.URL)
                    }
                    .padding(.vertical, 2)
                }
                .onDelete { translation.art.remove(atOffsets: $0) }

                Menu {
                    ForEach(unusedArtKeys, id: \.self) { key in
                        Button(key) {
                            translation.art.append(MediaEditDocument.ArtEntry(key: key))
                        }
                    }
                    Button("Vlastní klíč…") {
                        translation.art.append(MediaEditDocument.ArtEntry())
                    }
                } label: {
                    Label("Přidat obrázek", systemImage: "plus")
                }
            } header: {
                Text("Obrázky")
            } footer: {
                Text("poster používá katalog, poster_textless hero na domovské, "
                     + "fanart hero v detailu, clearlogo se kreslí přes ně, "
                     + "thumb a still karty epizod. U sezóny bez vlastního "
                     + "fanartu se bere pozadí seriálu. Řádek s prázdnou "
                     + "adresou se při uložení zahodí.")
            }
        }
            .listRowBackground(SCCRowBackground())
        }
        .sccGlassForm()
        .navigationTitle(translation.lang.isEmpty ? "Překlad" : translation.lang.uppercased())
        .navigationBarTitleDisplayMode(.inline)
    }

    private var unusedArtKeys: [String] {
        let used = Set(translation.art.map(\.key))
        return MediaEditDocument.knownArtKeys.filter { !used.contains($0) }
    }
}

// MARK: - Detail jednoho herce

private struct CastEditor: View {
    @Binding var member: MediaEditDocument.CastEntry

    var body: some View {
        Form {
            Group {
            Section("Herec") {
                TextField("Jméno", text: $member.name)
                TextField("Role", text: $member.role)
            }
            Section("Fotka") {
                TextField("https://…", text: $member.thumbnail, axis: .vertical)
                    .lineLimit(1...3)
                    .font(.caption)
                    .fieldCapitalization(.never)
                    .autocorrectionDisabled()
                    .fieldKeyboard(.URL)
            }
            Section {
                TextField("Pořadí", text: $member.order)
                    .fieldKeyboard(.numberPad)
            } footer: {
                Text("Nižší číslo = dřív v seznamu.")
            }
        }
            .listRowBackground(SCCRowBackground())
        }
        .sccGlassForm()
        .navigationTitle(member.name.isEmpty ? "Herec" : member.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Řádek s popiskem nad polem

/// `LabeledContent` neumí editovatelné pole s popiskem nad ním, a popisek
/// vedle pole na iPhonu ukrojí půlku šířky. Tohle je ta druhá varianta.
struct LabeledField: View {
    let label: String
    @Binding var text: String
    var placeholder: String = ""
    var keyboard: FieldKeyboard = .default
    var autocapitalization: FieldCapitalization = .sentences

    init(_ label: String,
         text: Binding<String>,
         placeholder: String = "",
         keyboard: FieldKeyboard = .default,
         autocapitalization: FieldCapitalization = .sentences) {
        self.label = label
        self._text = text
        self.placeholder = placeholder
        self.keyboard = keyboard
        self.autocapitalization = autocapitalization
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(placeholder.isEmpty ? label : placeholder, text: $text)
                .fieldKeyboard(keyboard)
                .fieldCapitalization(autocapitalization)
        }
        .padding(.vertical, 1)
    }
}

// MARK: - Řádek jen pro čtení

/// Pole, které se v editoru needituje. Popisek i hodnota mají barvu
/// `Color.secondary` a zámek, aby se nepletly s editovatelnými poli
/// (ta mají bílý text). Používá Spravovat i Upravit stream.
struct ReadOnlyRow: View {
    let label: String
    let value: String
    var monospaced = false
    /// Dlouhá hodnota (název souboru) pod popiskem místo vedle něj.
    var stacked = false

    init(_ label: String, value: String, monospaced: Bool = false, stacked: Bool = false) {
        self.label = label
        self.value = value
        self.monospaced = monospaced
        self.stacked = stacked
    }

    var body: some View {
        Group {
            if stacked {
                VStack(alignment: .leading, spacing: 4) {
                    labelView.font(.caption)
                    valueView
                }
                .padding(.vertical, 1)
            } else {
                LabeledContent {
                    valueView
                } label: {
                    labelView
                }
            }
        }
        .foregroundStyle(Color.secondary)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Jen pro čtení")
    }

    private var labelView: some View {
        HStack(spacing: 5) {
            Image(systemName: "lock.fill")
                .font(.caption2)
            Text(label)
        }
    }

    private var valueView: some View {
        Text(value)
            .font(monospaced ? .callout.monospaced() : nil)
            .foregroundStyle(Color.secondary)
            .textSelection(.enabled)
            .multilineTextAlignment(stacked ? .leading : .trailing)
    }
}

// MARK: - Pomocné typy převzaté z iOS-SCC (Platform.swift, Models.swift)

enum MediaType: String, Codable, Hashable {
    case movie, tvshow, season, episode
    case unknown

    var label: String {
        switch self {
        case .movie: "Film"
        case .tvshow: "Seriál"
        case .season: "Sezóna"
        case .episode: "Epizoda"
        case .unknown: "Neznámý"
        }
    }
}

enum FieldKeyboard {
    case `default`, URL, numberPad, decimalPad, emailAddress
}

enum FieldCapitalization {
    case never, characters, words, sentences
}

extension View {
    @ViewBuilder
    func fieldKeyboard(_ keyboard: FieldKeyboard) -> some View {
        switch keyboard {
        case .default: self.keyboardType(.default)
        case .URL: self.keyboardType(.URL)
        case .numberPad: self.keyboardType(.numberPad)
        case .decimalPad: self.keyboardType(.decimalPad)
        case .emailAddress: self.keyboardType(.emailAddress)
        }
    }

    @ViewBuilder
    func fieldCapitalization(_ mode: FieldCapitalization) -> some View {
        switch mode {
        case .never: self.textInputAutocapitalization(.never)
        case .characters: self.textInputAutocapitalization(.characters)
        case .words: self.textInputAutocapitalization(.words)
        case .sentences: self.textInputAutocapitalization(.sentences)
        }
    }
}


extension View {
    /// Formulář na skleněném pozadí okna (jako ostatní okna aplikace).
    func sccGlassForm() -> some View {
        scrollContentBackground(.hidden)
            .containerBackground(.clear, for: .navigation)
    }
}

/// Světlejší pozadí řádků formulářů a seznamů v oknech – jako karty streamů.
struct SCCRowBackground: View {
    var body: some View {
        Rectangle().fill(.white.opacity(0.07))
    }
}


/// Sezóny a epizody v editoru seriálu (u sezóny jen epizody): sezóna se rozbalí na místě
/// a každá položka otevře svůj editor ve stejném okně.
struct SCCChildrenEditSection: View {
    let parentID: String
    let isShow: Bool
    var onSaved: () -> Void = {}

    @State private var children: [SCCAccount.Child]?
    @State private var episodes: [String: [SCCAccount.Child]] = [:]
    @State private var expanded: Set<String> = []
    @State private var error: String?

    var body: some View {
        Section {
            if let error {
                Text(error).font(.caption).foregroundStyle(.orange)
            } else if let children {
                if children.isEmpty {
                    Text(isShow ? "Seriál zatím nemá sezóny." : "Sezóna nemá epizody.").foregroundStyle(.secondary)
                }
                ForEach(children) { child in
                    if isShow {
                        season(child)
                    } else {
                        episodeLink(child)
                    }
                }
            } else {
                HStack { Spacer(); ProgressView(); Spacer() }
            }
        } header: {
            Text(isShow ? "Sezóny a epizody" : "Epizody")
        } footer: {
            Text(isShow ? "Rozbal sezónu a klepni na epizodu. Úpravy každé položky se ukládají v jejím editoru."
                 : "Klepni na epizodu. Úpravy se ukládají v jejím editoru.")
        }
        .task {
            guard children == nil else { return }
            do { children = try await SCCAccount.shared.children(of: parentID) }
            catch { self.error = error.localizedDescription }
        }
    }

    private func season(_ child: SCCAccount.Child) -> some View {
        DisclosureGroup(isExpanded: Binding(
            get: { expanded.contains(child.id) },
            set: { open in
                if open { expanded.insert(child.id) } else { expanded.remove(child.id) }
            })) {
            NavigationLink {
                MediaEditView(mediaId: child.id, onSaved: onSaved)
            } label: {
                Label("Upravit sezónu", systemImage: "pencil")
            }
            if let list = episodes[child.id] {
                ForEach(list) { episodeLink($0) }
            } else {
                HStack { Spacer(); ProgressView(); Spacer() }
                    .task {
                        episodes[child.id] = (try? await SCCAccount.shared.children(of: child.id)) ?? []
                    }
            }
        } label: {
            HStack {
                Text(Self.seasonName(child))
                Spacer()
                if let count = episodes[child.id]?.count {
                    Text("\(count) epizod").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func episodeLink(_ child: SCCAccount.Child) -> some View {
        NavigationLink {
            MediaEditView(mediaId: child.id, onSaved: onSaved)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.episodeName(child)).lineLimit(1)
                Text(child.streams == 0 ? "bez streamů" : "streamů \(child.streams)")
                    .font(.caption)
                    .foregroundStyle(child.streams == 0 ? .orange : .secondary)
            }
        }
    }

    static func seasonName(_ child: SCCAccount.Child) -> String {
        child.season.map { $0 == 0 ? "Speciály" : "\($0). sezóna" } ?? (child.title ?? "Sezóna")
    }

    static func episodeName(_ child: SCCAccount.Child) -> String {
        let code = String(format: "S%02dE%02d", child.season ?? 0, child.episode ?? 0)
        return child.title.map { "\(code) \($0)" } ?? code
    }
}


/// Editor seriálu s přepínačem v hlavičce: Seriál / Sezóna / Epizoda.
/// U sezóny a epizody vybírá rozbalovací nabídka, kterou položku upravit;
/// pod hlavičkou je vždy editor vybrané položky.
struct SCCSeriesEditor: View {
    let showID: String
    var onSaved: () -> Void = {}

    enum Scope: String, CaseIterable, Identifiable {
        case show = "Seriál", season = "Sezóna", episode = "Epizoda"
        var id: String { rawValue }
    }

    @State private var scope: Scope = .show
    @State private var seasons: [SCCAccount.Child] = []
    @State private var episodes: [String: [SCCAccount.Child]] = [:]
    @State private var seasonID: String?
    @State private var episodeID: String?
    @State private var loadError: String?

    private var editedID: String? {
        switch scope {
        case .show: showID
        case .season: seasonID
        case .episode: episodeID
        }
    }

    var body: some View {
        Group {
            if let editedID {
                MediaEditView(mediaId: editedID, onSaved: onSaved, showsClose: true)
                    .id(editedID)
            } else {
                ContentUnavailableView(loadError ?? (scope == .season ? "Seriál nemá sezóny" : "Sezóna nemá epizody"),
                                       systemImage: "rectangle.stack")
                    .containerBackground(.clear, for: .navigation)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { header }
        .task { await loadSeasons() }
        .onChange(of: seasonID) { _, id in Task { await loadEpisodes(id) } }
    }

    private var header: some View {
        VStack(spacing: 10) {
            Picker("Úprava", selection: $scope) {
                ForEach(Scope.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)

            if scope != .show {
                HStack(spacing: 10) {
                    menu(title: seasons.first { $0.id == seasonID }.map(SCCChildrenEditSection.seasonName) ?? "Sezóna",
                         items: seasons, selection: $seasonID, name: SCCChildrenEditSection.seasonName)
                    if scope == .episode {
                        let list = seasonID.flatMap { episodes[$0] } ?? []
                        menu(title: list.first { $0.id == episodeID }.map(SCCChildrenEditSection.episodeName) ?? "Epizoda",
                             items: list, selection: $episodeID, name: SCCChildrenEditSection.episodeName)
                    }
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private func menu(title: String, items: [SCCAccount.Child], selection: Binding<String?>,
                      name: @escaping (SCCAccount.Child) -> String) -> some View {
        Menu {
            Picker(title, selection: selection) {
                ForEach(items) { Text(name($0)).tag(Optional($0.id)) }
            }
        } label: {
            HStack(spacing: 6) {
                Text(title).lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold))
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 38)
            .background(.white.opacity(0.07), in: .capsule)
            .overlay(Capsule().stroke(.white.opacity(0.22)))
        }
        .disabled(items.isEmpty)
    }

    private func loadSeasons() async {
        guard seasons.isEmpty else { return }
        do {
            seasons = try await SCCAccount.shared.children(of: showID)
            seasonID = seasons.first { ($0.season ?? 0) > 0 }?.id ?? seasons.first?.id
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func loadEpisodes(_ season: String?) async {
        guard let season else { episodeID = nil; return }
        if episodes[season] == nil {
            episodes[season] = (try? await SCCAccount.shared.children(of: season)) ?? []
        }
        // Při změně sezóny vybrat její první epizodu.
        if let list = episodes[season], !list.contains(where: { $0.id == episodeID }) {
            episodeID = list.first?.id
        }
    }
}
