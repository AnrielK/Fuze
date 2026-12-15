import SwiftUI

/// Doplňky (addony Stremio): přidání, zapnutí a vypnutí, časový limit, export a import.
struct AddonsView: View {
    @Environment(AddonStore.self) private var store
    @Environment(Ambient.self) private var ambient
    @AppStorage(AddonClient.timeoutKey) private var timeout = 30.0
    @State private var input = ""
    @State private var error: String?
    @State private var adding = false
    @State private var expanded: Set<String> = []
    @State private var exporting = false
    @State private var importing = false
    /// Adresa addonu otevřeného k úpravě.
    @State private var editing: String?
    /// Addon čekající na potvrzení smazání.
    @State private var removing: String?
    @State private var refreshing: Set<String> = []

    var body: some View {
        List {
            if !store.urls.isEmpty {
                Section("Přehled") { overview }
            }
            Section {
                HStack {
                    TextField("https://…", text: $input)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { Task { await add() } }
                    Button(adding ? "…" : "Přidat") { Task { await add() } }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .disabled(adding || input.isEmpty)
                }
                if let error { Text(error).font(.fuzeMeta).foregroundStyle(.red) }
                if input.lowercased().hasPrefix("http://") {
                    // Adresa doplňku často nese osobní klíč (Stream Cinema: přihlášení k Webshare).
                    Text("Přes http jde adresa i s klíčem nezašifrovaně. Stream Cinema přes http nepůjde použít pro přihlášení k databázi.")
                        .font(.fuzeMeta).foregroundStyle(.orange)
                }
            } footer: {
                Text("Vlož adresu manifestu doplňku, třeba Stream Cinema. Doplňky dodávají katalogy, informace o titulech a zdroje k přehrání.")
            }

            if !store.urls.isEmpty {
                Section {
                    ForEach(store.urls, id: \.self) { base in
                        row(base)
                    }
                    .onDelete { offsets in
                        offsets.map { store.urls[$0] }.forEach(store.remove)
                    }
                } footer: {
                    Text("Přepínačem doplněk zapneš nebo vypneš, šipkou zobrazíš, co umí. Tlačítky ho aktualizuješ, otevřeš jeho nastavení nebo smažeš.")
                }
            }

            Section {
                Picker("Časový limit", selection: $timeout) {
                    ForEach([10.0, 20.0, 30.0, 60.0], id: \.self) { Text("\(Int($0)) sekund").tag($0) }
                }
                .pickerStyle(.menu)
            } footer: {
                Text("Jak dlouho se čeká na odpověď každého doplňku, než se to vzdá.")
            }

            Section {
                Button { exporting = true } label: {
                    Label("Exportovat doplňky (\(store.urls.count))", systemImage: "square.and.arrow.up")
                }
                .disabled(store.urls.isEmpty)
                Button { importing = true } label: {
                    Label("Importovat doplňky", systemImage: "square.and.arrow.down")
                }
            } footer: {
                Text("Sdílej seznam doplňků nebo je obnov ze zálohy.")
            }
            .foregroundStyle(.primary)
        }
        .navigationTitle("Doplňky")
        .navigationBarTitleDisplayMode(.large)
        .refreshable { await store.reload() }
        .navigationDestination(item: $editing) { AddonConfigView(base: $0) }
        .confirmationDialog("Smazat doplněk?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible) {
            Button("Smazat", role: .destructive) {
                if let removing { withAnimation { store.remove(removing) } }
            }
        } message: {
            Text("Zmizí i jeho katalogy na domovské obrazovce. Vrátit ho můžeš zadáním adresy.")
        }
        .sheet(isPresented: $exporting) {
            ExportAddonsView()
                .presentationDetents([.medium, .large])
                .presentationBackground { GlassSheetBackground(url: ambient.url) }
        }
        .sheet(isPresented: $importing) {
            ImportAddonsView()
                .presentationDetents([.medium, .large])
                .presentationBackground { GlassSheetBackground(url: ambient.url) }
        }
    }

    @ViewBuilder
    private func row(_ base: String) -> some View {
        let addon = store.installed.first { $0.base == base }
        let enabled = store.isEnabled(base)
        let open = expanded.contains(base)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Image(systemName: "puzzlepiece.extension")
                    .font(.title3)
                    .frame(width: 28)
                // Adresa může obsahovat token, proto se zobrazuje jen server.
                Text(addon?.manifest.name ?? URL(string: base)?.host() ?? "Doplněk")
                    .font(.fuzeRowTitle)
                Spacer()
                Toggle("Zapnuto", isOn: Binding(get: { enabled }, set: { store.setEnabled(base, $0) }))
                    .labelsHidden()
            }
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    if let failure = store.failures[base] {
                        Text(failure).font(.fuzeMeta).foregroundStyle(.red)
                    } else if let description = addon?.manifest.description {
                        Text(description).font(.fuzeSubtitle).foregroundStyle(.secondary).lineLimit(open ? nil : 1)
                    } else if addon == nil && store.isLoading {
                        Text("Načítám…").font(.fuzeSubtitle).foregroundStyle(.secondary)
                    }
                    if let addon {
                        HStack(spacing: 6) {
                            if let version = addon.manifest.version { Text("v\(version)").fontWeight(.semibold) }
                            Text(addon.manifest.resources.map(\.name).joined(separator: ", "))
                        }
                        .font(.fuzeSubtitle)
                        .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Button {
                    withAnimation(.snappy) {
                        if open { expanded.remove(base) } else { expanded.insert(base) }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .rotationEffect(.degrees(open ? 180 : 0))
                        .foregroundStyle(.secondary)
                        .padding(6)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(open ? "Skrýt podrobnosti" : "Zobrazit podrobnosti")
            }
            .padding(.leading, 40)
            if open, let addon {
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("Typy", value: addon.manifest.types.joined(separator: ", "))
                    if !addon.manifest.catalogs.isEmpty {
                        LabeledContent("Katalogy", value: "\(addon.manifest.catalogs.count)")
                        ForEach(Array(addon.manifest.catalogs.enumerated()), id: \.offset) { _, catalog in
                            Text("• \(catalog.name ?? catalog.id) (\(catalog.type))")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .font(.footnote)
                .padding(.leading, 40)
                .transition(.opacity)
            }
            HStack(spacing: 10) {
                Spacer()
                actionButton("Aktualizovat", refreshing.contains(base) ? "hourglass" : "arrow.clockwise") {
                    Task {
                        refreshing.insert(base)
                        await store.refresh(base)
                        refreshing.remove(base)
                    }
                }
                .disabled(refreshing.contains(base))
                actionButton("Nastavení", "gearshape") { editing = base }
                actionButton("Smazat", "trash", role: .destructive) { removing = base }
            }
            .padding(.top, 4)
        }
        .opacity(enabled ? 1 : 0.5)
        .padding(.vertical, 4)
        .contextMenu {
            Button(enabled ? "Vypnout" : "Zapnout", systemImage: enabled ? "pause.circle" : "play.circle") {
                store.setEnabled(base, !enabled)
            }
            Button("Upravit", systemImage: "slider.horizontal.3") { editing = base }
            Button("Kopírovat adresu", systemImage: "doc.on.doc") { UIPasteboard.general.string = base + "/manifest.json" }
            Button("Odebrat", systemImage: "trash", role: .destructive) { store.remove(base) }
        }
    }

    /// Kulaté tlačítko u doplňku (vlastní styl, ať v řádku seznamu reaguje každé zvlášť).
    private func actionButton(_ title: String, _ symbol: String, role: ButtonRole? = nil,
                              action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(role == .destructive ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
                .frame(width: 40, height: 40)
                .background(.white.opacity(0.08), in: .circle)
                .overlay(Circle().stroke(.white.opacity(0.12)))
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(title)
    }

    /// Počet doplňků, zapnutých a jejich katalogů.
    private var overview: some View {
        let active = store.urls.filter { store.isEnabled($0) }.count
        let catalogs = store.addons.reduce(0) { $0 + $1.manifest.catalogs.count }
        return HStack(spacing: 0) {
            stat(store.urls.count, "Doplňky")
            Divider().frame(height: 44)
            stat(active, "Aktivní")
            Divider().frame(height: 44)
            stat(catalogs, "Katalogy")
        }
        .padding(.vertical, 6)
    }

    private func stat(_ value: Int, _ title: String) -> some View {
        VStack(spacing: 2) {
            Text("\(value)").font(.system(.title, design: .rounded, weight: .bold)).monospacedDigit()
            Text(title).font(.fuzeSubtitle).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func add() async {
        guard !input.isEmpty else { return }
        adding = true
        defer { adding = false }
        do {
            try await store.add(input)
            input = ""
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Formát exportu: seznam adres manifestů.
private struct AddonExport: Codable {
    var addons: [String]
}

private struct InfoCard: View {
    let title: String
    let text: String
    var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: "info.circle").font(.fuzeRowTitle)
            Text(text).font(.fuzeSubtitle).foregroundStyle(.secondary)
            if let note { Text(note).font(.footnote).foregroundStyle(.tertiary) }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.06), in: .rect(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(0.1)))
    }
}

private struct SheetHeader: View {
    let title: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack {
            Text(title).font(.fuzeSection)
            Spacer()
            Button("Zavřít", systemImage: "xmark") { dismiss() }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
        }
    }
}

private struct ExportAddonsView: View {
    @Environment(AddonStore.self) private var store
    @State private var copied = false

    private var json: String {
        let urls = store.urls.map { $0 + "/manifest.json" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        return (try? encoder.encode(AddonExport(addons: urls))).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                SheetHeader(title: "Exportovat doplňky")
                Divider()
                InfoCard(title: "O exportu",
                         text: "Vyexportovaný JSON můžeš sdílet nebo si ho uložit jako zálohu. Adresy mohou obsahovat přihlašovací token, sdílej je jen s lidmi, kterým věříš.",
                         note: "Vyexportuje se \(store.urls.count) doplňků.")
                Button {
                    UIPasteboard.general.string = json
                    copied = true
                } label: {
                    Label(copied ? "Zkopírováno" : "Kopírovat JSON do schránky",
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.glass)
                ShareLink(item: json) {
                    Label("Sdílet", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.glass)
            }
            .padding(20)
        }
    }
}

private struct ImportAddonsView: View {
    @Environment(AddonStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var fromURL = true
    @State private var text = ""
    @State private var found: [String] = []
    @State private var chosen: Set<String> = []
    @State private var loading = false
    @State private var message: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                SheetHeader(title: "Importovat doplňky")
                Picker("Zdroj", selection: $fromURL) {
                    Text("URL").tag(true)
                    Text("Vložit JSON").tag(false)
                }
                .pickerStyle(.segmented)
                Divider()
                InfoCard(title: "O importu",
                         text: fromURL ? "Vlož adresu souboru JSON se seznamem doplňků. Pak si vybereš, které přidat."
                                       : "Vlož JSON se seznamem doplňků. Pak si vybereš, které přidat.",
                         note: "Doplňky, které už máš, se přeskočí.")
                if found.isEmpty {
                    Text(fromURL ? "Adresa JSON" : "JSON").font(.fuzeRowTitle)
                    Group {
                        if fromURL {
                            HStack {
                                Image(systemName: "link").foregroundStyle(.secondary)
                                TextField("Vlož adresu JSON…", text: $text)
                                    .keyboardType(.URL)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                            }
                        } else {
                            TextField("{ \"addons\": [ … ] }", text: $text, axis: .vertical)
                                .lineLimit(4...10)
                                .font(.footnote.monospaced())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    }
                    .padding(14)
                    .background(.white.opacity(0.06), in: .rect(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.1)))
                    Button { Task { await preview() } } label: {
                        Label(loading ? "Načítám…" : "Náhled doplňků", systemImage: "eye")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.glass)
                    .disabled(text.isEmpty || loading)
                } else {
                    Text("Nalezeno \(found.count)").font(.fuzeRowTitle)
                    ForEach(found, id: \.self) { url in
                        let installed = isInstalled(url)
                        Button {
                            if chosen.contains(url) { chosen.remove(url) } else { chosen.insert(url) }
                        } label: {
                            HStack {
                                Image(systemName: chosen.contains(url) ? "checkmark.circle.fill" : "circle")
                                Text(URL(string: url)?.host() ?? url).lineLimit(1)
                                Spacer()
                                if installed { Text("Už přidáno").font(.fuzeMeta).foregroundStyle(.secondary) }
                            }
                        }
                        .disabled(installed)
                        .foregroundStyle(.primary)
                        .padding(.vertical, 4)
                    }
                    Button { Task { await importChosen() } } label: {
                        Label(loading ? "Přidávám…" : "Importovat (\(chosen.count))", systemImage: "square.and.arrow.down")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.glass)
                    .disabled(chosen.isEmpty || loading)
                }
                if let message { Text(message).font(.footnote).foregroundStyle(.red) }
            }
            .padding(20)
        }
        .onChange(of: fromURL) {
            text = ""
            found = []
            message = nil
        }
    }

    private func isInstalled(_ url: String) -> Bool {
        guard let base = try? AddonClient.baseURL(from: url) else { return false }
        return store.urls.contains(base)
    }

    /// Přijme `{"addons": [...]}`, samotné pole adres i export widgetů s addony.
    private func parse(_ data: Data) -> [String] {
        if let export = try? JSONDecoder().decode(AddonExport.self, from: data) { return export.addons }
        if let list = try? JSONDecoder().decode([String].self, from: data) { return list }
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let map = object["addons"] as? [String: Any] { return map.keys.sorted() }
            if let list = object["addons"] as? [[String: Any]] {
                return list.compactMap { ($0["transportUrl"] ?? $0["url"] ?? $0["manifest"]) as? String }
            }
        }
        return []
    }

    private func preview() async {
        loading = true
        defer { loading = false }
        message = nil
        var data = Data(text.utf8)
        if fromURL {
            guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                message = "Neplatná adresa."
                return
            }
            do {
                data = try await URLSession.shared.data(from: url).0
            } catch {
                message = error.localizedDescription
                return
            }
        }
        let urls = parse(data).filter { (try? AddonClient.baseURL(from: $0)) != nil }
        guard !urls.isEmpty else {
            message = "V JSON nejsou žádné doplňky."
            return
        }
        found = urls
        chosen = Set(urls.filter { !isInstalled($0) })
    }

    private func importChosen() async {
        loading = true
        defer { loading = false }
        var failed = 0
        for url in found where chosen.contains(url) {
            do { try await store.add(url) } catch { failed += 1 }
        }
        if failed == 0 {
            dismiss()
        } else {
            message = "\(failed) doplňků se nepodařilo přidat."
        }
    }
}
