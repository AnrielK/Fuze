import SwiftUI
import UIKit

enum EditorRoute: Hashable {
    case settings(String)
    case styles
    case source(WidgetStyle)
    case new(WidgetStyle, WidgetSource?)
}

struct WidgetEditorView: View {
    @Environment(Ambient.self) private var ambient
    @Environment(AddonStore.self) private var store
    @Environment(WidgetStore.self) private var widgets
    @Environment(\.dismiss) private var dismiss
    @State private var path: [EditorRoute] = []
    @State private var exporting = false
    @State private var importing = false
    @State private var confirmRemoveAll = false

    private let columns = [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)]

    var body: some View {
        let list = widgets.widgets(store.addons)
        NavigationStack(path: $path) {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(list) { widget in
                        NavigationLink(value: EditorRoute.settings(widget.id)) { WidgetTile(widget: widget) }
                            .buttonStyle(.plain)
                            .overlay(alignment: .bottomTrailing) {
                                Button("Odebrat", systemImage: "trash") {
                                    withAnimation { widgets.edit(store.addons) { $0.removeAll { $0.id == widget.id } } }
                                }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.glass)
                                .buttonBorderShape(.circle)
                                .padding(10)
                            }
                            .draggable(widget.id)
                            .dropDestination(for: String.self) { ids, _ in
                                guard let id = ids.first, id != widget.id else { return false }
                                withAnimation { widgets.move(id, before: widget.id, addons: store.addons) }
                                return true
                            }
                    }
                    NavigationLink(value: EditorRoute.styles) {
                        RoundedRectangle(cornerRadius: 22)
                            .fill(.white.opacity(0.06))
                            .aspectRatio(0.72, contentMode: .fit)
                            .overlay { Image(systemName: "plus").font(.system(size: 34, weight: .light)) }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Přidat widget")
                }
                .padding()

                Text("Pořadí změníš podržením a přetažením dlaždice.")
                    .font(.caption).foregroundStyle(.secondary)

                LazyVGrid(columns: columns, spacing: 12) {
                    actionButton("Obnovit výchozí", "arrow.counterclockwise") {
                        withAnimation { widgets.restoreStarter() }
                    }
                    actionButton("Odebrat vše", "trash") { confirmRemoveAll = true }
                    actionButton("Exportovat", "square.and.arrow.up") { exporting = true }
                    actionButton("Importovat", "square.and.arrow.down") { importing = true }
                }
                .padding()
            }
            .containerBackground(.clear, for: .navigation)
            .navigationTitle("Tvoje widgety")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Zavřít", systemImage: "xmark") { dismiss() }
                }
            }
            .navigationDestination(for: EditorRoute.self) { route in
                switch route {
                case .settings(let id): WidgetSettingsView(widgetID: id)
                case .styles: ChooseStyleView { path.append(.source($0)) }
                case .source(let style): ChooseSourceView { path.append(.new(style, $0)) }
                case .new(let style, let source): NewWidgetView(style: style, fixedSource: source) { path = [] }
                }
            }
            .confirmationDialog("Odebrat všechny widgety?", isPresented: $confirmRemoveAll, titleVisibility: .visible) {
                Button("Odebrat vše", role: .destructive) {
                    withAnimation { widgets.edit(store.addons) { $0.removeAll() } }
                }
            }
            .sheet(isPresented: $exporting) {
                ExportWidgetsView().presentationBackground { GlassSheetBackground(url: ambient.url) }
            }
            .sheet(isPresented: $importing) {
                ImportWidgetsView().presentationBackground { GlassSheetBackground(url: ambient.url) }
            }
        }
    }

    private func actionButton(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.subheadline)
                    .frame(width: 30, height: 30)
                    .background(.white.opacity(0.1), in: .circle)
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            .editorPill(horizontal: 8, vertical: 7)
        }
        .buttonStyle(.plain)
    }
}

/// Nízká kapsle s jemným okrajem pro tlačítka a pole v editoru.
private extension View {
    func editorPill(horizontal: CGFloat = 14, vertical: CGFloat = 9) -> some View {
        padding(.horizontal, horizontal)
            .padding(.vertical, vertical)
            .background(.white.opacity(0.07), in: .capsule)
            .overlay(Capsule().stroke(.white.opacity(0.15)))
            .contentShape(.capsule)
    }
}

/// Zaoblená karta s jemným okrajem, společná pro editor, export a import.
struct EditorCard<Content: View>: View {
    var padding: CGFloat = 16
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.06), in: .rect(cornerRadius: 24))
            .overlay(RoundedRectangle(cornerRadius: 24).stroke(.white.opacity(0.08)))
    }
}

/// Můj seznam / Pokračovat ve sledování: výběr Vše / Filmy / Seriály ve stylu katalogů u addonů.
private struct MediaTypePicker: View {
    let source: WidgetSource
    @Binding var selection: String?

    private var title: String { source == .watchlist ? "Můj seznam" : "Pokračovat ve sledování" }
    private var symbol: String { source == .watchlist ? "bookmark.fill" : "play.circle.fill" }
    private let options: [(value: String?, title: String)] = [(nil, "Vše"), ("movie", "Filmy"), ("series", "Seriály")]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.subheadline)
                    .frame(width: 34, height: 34)
                    .background(.white.opacity(0.1), in: .circle)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text("Co zobrazit").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .background(.white.opacity(0.07), in: .capsule)
            .overlay(Capsule().stroke(.white.opacity(0.15)))
            ForEach(options, id: \.title) { option in
                Button {
                    selection = option.value
                } label: {
                    HStack {
                        Text(option.title).lineLimit(1)
                        Spacer()
                        RadioMark(on: selection == option.value)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.white.opacity(0.05), in: .rect(cornerRadius: 18))
                    .overlay(RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(selection == option.value ? 0.35 : 0.1)))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .padding(.leading, 18)
            }
        }
    }
}

struct RadioMark: View {
    let on: Bool

    var body: some View {
        Image(systemName: on ? "checkmark.circle.fill" : "circle")
            .font(.title2)
            .foregroundStyle(on ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
            .symbolRenderingMode(.hierarchical)
            .accessibilityLabel(on ? "Vybráno" : "Nevybráno")
    }
}

private struct ChooseStyleView: View {
    @Environment(AddonStore.self) private var store
    /// Obsah náhledů; u úpravy katalogového widgetu jeho vlastní katalog.
    let sample: WidgetSource?
    let onContinue: (WidgetStyle) -> Void
    @State private var selected: WidgetStyle

    init(initial: WidgetStyle = .classic, sample: WidgetSource? = nil, onContinue: @escaping (WidgetStyle) -> Void) {
        _selected = State(initialValue: initial)
        self.onContinue = onContinue
        if case .catalog? = sample { self.sample = sample } else { self.sample = nil }
    }

    var body: some View {
        // Náhledy jinak používají první katalog, aby bylo vidět, jak bude styl vypadat s opravdovými plakáty.
        StyleGallery(selected: $selected, sample: sample ?? HomeRow.all(store.addons).first?.source ?? .watchlist)
            .containerBackground(.clear, for: .navigation)
            .navigationTitle("Vyber styl")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Pokračovat") { onContinue(selected) }
                }
            }
    }
}

/// Seznam stylů s živými náhledy; sdílí ho přidání i úprava widgetu.
private struct StyleGallery: View {
    @Binding var selected: WidgetStyle
    let sample: WidgetSource
    @State private var shuffle = 0

    var body: some View {
        WidgetData(source: sample, content: list)
    }

    private func rotate(_ items: [MetaPreview], by amount: Int) -> [MetaPreview] {
        guard !items.isEmpty else { return items }
        let start = amount % items.count
        return Array(items[start...]) + Array(items[..<start])
    }

    private func list(_ state: WidgetState) -> some View {
        let items: [MetaPreview] = state.items.map(\.preview)
        let rotated = rotate(items, by: shuffle * 3)
        return ScrollView {
            VStack(spacing: 16) {
                HStack {
                    Text("VYBER STYL WIDGETU").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Zamíchat náhledy") { withAnimation { shuffle += 1 } }
                        .font(.subheadline.weight(.semibold))
                        .buttonStyle(.glass)
                        .disabled(items.count < 4)
                }
                ForEach(WidgetStyle.allCases) { style in
                    Button {
                        selected = style
                    } label: {
                        EditorCard {
                            VStack(alignment: .leading, spacing: 14) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(style.name).font(.headline)
                                        Text(style.summary).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    RadioMark(on: selected == style)
                                }
                                StylePreview(style: style, items: rotated)
                            }
                        }
                        .overlay {
                            if selected == style {
                                RoundedRectangle(cornerRadius: 24).stroke(.white.opacity(0.5), lineWidth: 1.5)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding()
        }
    }
}

private struct ChooseSourceView: View {
    /// Zdroj upravovaného widgetu, zvýrazní se.
    var current: WidgetSource? = nil
    /// nil = katalogy addonů, vybere se v dalším kroku.
    let onPick: (WidgetSource?) -> Void

    private var currentKind: Int? {
        switch current {
        case .catalog?: 0
        case .watchlist?: 1
        case .continueWatching?: 2
        case .thematic?: 3
        case nil: nil
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("VYBER ZDROJ OBSAHU").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                option("Katalogy addonů", "Položky z katalogů nainstalovaných addonů", "square.3.layers.3d", on: currentKind == 0) {
                    onPick(nil)
                }
                option("Můj seznam", "Uloženo v tomto zařízení", "bookmark.fill", on: currentKind == 1) {
                    onPick(.watchlist)
                }
                option("Pokračovat ve sledování", "Rozkoukané filmy a díly", "play.circle.fill", on: currentKind == 2) {
                    onPick(.continueWatching)
                }
                NavigationLink {
                    ThematicPickerView(current: current, onPick: onPick)
                } label: {
                    optionLabel("Tematický seznam", "Pohádky, Vánoce, Zlatý fond… ze Stream Cinema", "sparkles.rectangle.stack",
                                on: currentKind == 3)
                }
                .buttonStyle(.plain)
            }
            .padding()
        }
        .containerBackground(.clear, for: .navigation)
        .navigationTitle("Zdroj obsahu")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func option(_ title: String, _ detail: String, _ symbol: String, on: Bool = false,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) { optionLabel(title, detail, symbol, on: on) }
            .buttonStyle(.plain)
    }

    private func optionLabel(_ title: String, _ detail: String, _ symbol: String, on: Bool) -> some View {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.title3)
                    .frame(width: 46, height: 46)
                    .background(.white.opacity(0.1), in: .circle)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if on { RadioMark(on: true).padding(.trailing, 8) }
            }
            .padding(12)
            .background(.white.opacity(0.07), in: .capsule)
            .overlay(Capsule().stroke(.white.opacity(on ? 0.5 : 0.15), lineWidth: on ? 1.5 : 1))
    }
}

/// Výběr tematického seznamu Stream Cinema jako zdroje widgetu.
private struct ThematicPickerView: View {
    var current: WidgetSource?
    let onPick: (WidgetSource?) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("TEMATICKÝ SEZNAM").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(ThematicCatalog.all, id: \.key) { list in
                    let on = current == .thematic(key: list.key)
                    Button { onPick(.thematic(key: list.key)) } label: {
                        HStack(spacing: 14) {
                            Image(systemName: list.symbol)
                                .font(.body)
                                .frame(width: 38, height: 38)
                                .background(.white.opacity(0.1), in: .circle)
                            Text(list.label).font(.headline)
                            Spacer(minLength: 0)
                            if on { RadioMark(on: true).padding(.trailing, 8) }
                        }
                        .padding(10)
                        .background(.white.opacity(0.07), in: .capsule)
                        .overlay(Capsule().stroke(.white.opacity(on ? 0.5 : 0.15), lineWidth: on ? 1.5 : 1))
                    }
                    .buttonStyle(.plain)
                }
                Text("Filmy a seriály se štítkem seznamu, od nejnověji přidaných. Potřebuje doplněk Stream Cinema.")
                    .font(.footnote).foregroundStyle(.secondary).padding(.top, 4)
            }
            .padding()
        }
        .containerBackground(.clear, for: .navigation)
        .navigationTitle("Tematický seznam")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct NewWidgetView: View {
    @Environment(AddonStore.self) private var store
    @Environment(WidgetStore.self) private var widgets
    let style: WidgetStyle
    /// Pevný zdroj (Můj seznam, rozkoukané); bez něj se vybírá katalog.
    let fixedSource: WidgetSource?
    /// Při úpravě ID widgetu: název a katalog se předvyplní a Uložit ho přepíše.
    var editingID: String? = nil
    let onAdded: () -> Void

    @State private var title = ""
    @State private var picked: WidgetSource?
    @State private var loaded = false
    @State private var mediaType: String?

    private var source: WidgetSource? { fixedSource ?? picked }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: "textformat").foregroundStyle(.secondary)
                    TextField(source.map { WidgetStore.sourceName($0, addons: store.addons) } ?? "Název widgetu (nepovinné)",
                              text: $title)
                }
                .padding(14)
                .background(.white.opacity(0.07), in: .capsule)

                Text("Styl: \(style.name)").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)

                if let fixedSource {
                    MediaTypePicker(source: fixedSource, selection: $mediaType)
                } else {
                    CatalogPicker(picked: $picked)
                }
            }
            .padding()
        }
        .containerBackground(.clear, for: .navigation)
        .navigationTitle(editingID == nil ? "Nový widget" : "Upravit widget")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(editingID == nil ? "Přidat" : "Uložit") {
                    guard let source else { return }
                    let name = title.trimmingCharacters(in: .whitespaces)
                    widgets.edit(store.addons) { list in
                        if let editingID, let index = list.firstIndex(where: { $0.id == editingID }) {
                            list[index].style = style
                            list[index].source = source
                            list[index].title = name.isEmpty ? nil : name
                            list[index].mediaType = fixedSource == nil ? nil : mediaType
                        } else {
                            list.append(HomeWidget(style: style, source: source, title: name.isEmpty ? nil : name,
                                                   mediaType: fixedSource == nil ? nil : mediaType))
                        }
                    }
                    onAdded()
                }
                .disabled(source == nil)
            }
        }
        .onAppear {
            guard !loaded, let editingID,
                  let widget = widgets.widgets(store.addons).first(where: { $0.id == editingID }) else { return }
            loaded = true
            title = widget.title ?? ""
            if case .catalog = widget.source { picked = widget.source }
        }
    }
}

/// Katalogy seskupené podle addonů; skupinu s vybraným katalogem otevře hned.
private struct CatalogPicker: View {
    @Environment(AddonStore.self) private var store
    @Binding var picked: WidgetSource?
    @State private var open: Set<String> = []
    @State private var prepared = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(store.addons) { addon in addonGroup(addon) }
            if store.addons.isEmpty {
                Text("Nemáš nainstalovaný žádný addon s katalogy.").foregroundStyle(.secondary)
            }
        }
        // Vybraný katalog může dorazit až po zobrazení (předvyplnění při úpravě), skupina se otevře jednou.
        .onChange(of: picked, initial: true) {
            guard !prepared, case let .catalog(id, _, _)? = picked,
                  let addon = store.addons.first(where: { $0.manifest.id == id }) else { return }
            prepared = true
            open.insert(addon.id)
        }
    }

    @ViewBuilder
    private func addonGroup(_ addon: Addon) -> some View {
        let rows = addon.manifest.catalogs.filter { !$0.requiresInput }.map { HomeRow(addon: addon, catalog: $0) }
        if !rows.isEmpty {
            let expanded = open.contains(addon.id)
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    withAnimation(.snappy) {
                        if expanded { open.remove(addon.id) } else { open.insert(addon.id) }
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "square.3.layers.3d")
                            .font(.subheadline)
                            .frame(width: 34, height: 34)
                            .background(.white.opacity(0.1), in: .circle)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(addon.manifest.name).font(.headline)
                            Text(rows.count == 1 ? "1 katalog" : rows.count < 5 ? "\(rows.count) katalogy" : "\(rows.count) katalogů")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.down").rotationEffect(.degrees(expanded ? 180 : 0))
                            .padding(.trailing, 6)
                    }
                    .editorPill(horizontal: 8, vertical: 8)
                }
                .buttonStyle(.plain)
                if expanded {
                    ForEach(rows) { row in
                        Button {
                            picked = row.source
                        } label: {
                            // Jeden řádek: název katalogu a typ, ať je řádek nízký.
                            HStack {
                                Text(row.title).lineLimit(1)
                                Text(row.typeName).foregroundStyle(.secondary).lineLimit(1)
                                Spacer()
                                RadioMark(on: picked == row.source)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.white.opacity(0.05), in: .rect(cornerRadius: 18))
                            .overlay(RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(picked == row.source ? 0.35 : 0.1)))
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, 18)
                    }
                }
            }
        }
    }
}

// MARK: - Export a import

private struct ExportWidgetsView: View {
    @Environment(AddonStore.self) private var store
    @Environment(WidgetStore.self) private var widgets
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String> = []
    @State private var includeAddons = true
    @State private var copied = false

    var body: some View {
        let list = widgets.widgets(store.addons)
        let chosen = list.filter { selected.contains($0.id) }
        let bundle = widgets.bundle(chosen, addons: store.addons, includeAddons: includeAddons)
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    EditorCard {
                        HStack {
                            Image(systemName: "square.3.layers.3d")
                            Text("\(widgetCount(list.count)) k dispozici").font(.headline)
                            Spacer()
                            Button(selected.count == list.count ? "Zrušit výběr" : "Vybrat vše") {
                                selected = selected.count == list.count ? [] : Set(list.map(\.id))
                            }
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        }
                    }
                    EditorCard(padding: 0) {
                        VStack(spacing: 0) {
                            ForEach(Array(list.enumerated()), id: \.element.id) { index, widget in
                                if index > 0 { Divider().padding(.leading, 60) }
                                Button {
                                    if selected.contains(widget.id) { selected.remove(widget.id) } else { selected.insert(widget.id) }
                                } label: {
                                    HStack(spacing: 14) {
                                        RadioMark(on: selected.contains(widget.id))
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(widgets.title(widget, addons: store.addons)).font(.headline)
                                            Text("\(widget.style.name) · \(WidgetStore.sourceName(widget.source, addons: store.addons))")
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(16)
                                    .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    EditorCard {
                        Toggle("Přiložit adresy addonů", isOn: $includeAddons)
                        Text("Při importu se chybějící addony nainstalují samy. Adresa addonu může obsahovat tvůj přístupový token, sdílej ji jen s lidmi, kterým věříš.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    EditorCard {
                        Label("Shrnutí exportu", systemImage: "info.circle").font(.headline)
                        Text(chosen.isEmpty ? "Nic není vybráno. Vyber aspoň jeden widget."
                             : "\(widgetCount(chosen.count)), addonů: \(bundle.addons?.count ?? 0).")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Button {
                        UIPasteboard.general.string = bundle.json()
                        copied = true
                    } label: {
                        Label(copied ? "Zkopírováno do schránky" : "Exportovat \(widgetCount(chosen.count)) do schránky",
                              systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 52)
                    }
                    .buttonStyle(.glass)
                    .disabled(chosen.isEmpty)
                    if !chosen.isEmpty {
                        ShareLink(item: bundle.json(), subject: Text("Widgety Fuze")) {
                            Label("Sdílet…", systemImage: "square.and.arrow.up").font(.subheadline)
                        }
                    }
                }
                .padding()
            }
            .containerBackground(.clear, for: .navigation)
            .navigationTitle("Export widgetů")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Zavřít", systemImage: "xmark") { dismiss() } }
            }
            .onChange(of: selected) { copied = false }
            .onChange(of: includeAddons) { copied = false }
        }
    }
}

private struct ImportWidgetsView: View {
    @Environment(AddonStore.self) private var store
    @Environment(WidgetStore.self) private var widgets
    @Environment(\.dismiss) private var dismiss

    private enum Mode: String, CaseIterable { case url = "URL", paste = "Vložit JSON" }

    @State private var mode = Mode.url
    @State private var link = ""
    @State private var text = ""
    @State private var bundle: WidgetBundle?
    @State private var selected: Set<String> = []
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("Způsob", selection: $mode) {
                        ForEach(Mode.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    .pickerStyle(.segmented)

                    EditorCard {
                        Label("O importu", systemImage: "info.circle").font(.headline)
                        Text(mode == .url ? "Vlož adresu souboru JSON s widgety. Pak vybereš, které chceš přidat."
                             : "Vlož JSON zkopírovaný při exportu. Pak vybereš, které widgety chceš přidat.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Text("Chybějící addony z exportu se nainstalují samy.").font(.caption).foregroundStyle(.tertiary)
                    }

                    if mode == .url {
                        HStack {
                            Image(systemName: "link").foregroundStyle(.secondary)
                            TextField("Adresa souboru JSON", text: $link)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        .padding(16)
                        .background(.white.opacity(0.07), in: .rect(cornerRadius: 18))
                    } else {
                        TextEditor(text: $text)
                            .font(.caption.monospaced())
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 140)
                            .padding(10)
                            .background(.white.opacity(0.07), in: .rect(cornerRadius: 18))
                        Button("Vložit ze schránky", systemImage: "doc.on.clipboard") {
                            text = UIPasteboard.general.string ?? ""
                        }
                        .buttonStyle(.glass)
                    }

                    Button {
                        Task { await preview() }
                    } label: {
                        Label(busy ? "Načítám…" : "Náhled widgetů", systemImage: "eye")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 52)
                    }
                    .buttonStyle(.glass)
                    .disabled(busy || (mode == .url ? link.isEmpty : text.isEmpty))

                    if let error { Text(error).font(.caption).foregroundStyle(.red) }
                    if let bundle { previewList(bundle) }
                }
                .padding()
            }
            .containerBackground(.clear, for: .navigation)
            .navigationTitle("Import widgetů")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Zavřít", systemImage: "xmark") { dismiss() } }
            }
            .onChange(of: mode) { bundle = nil; error = nil }
        }
    }

    private func name(_ widget: HomeWidget) -> String {
        if let title = widget.title, !title.isEmpty { return title }
        if case let .catalog(addon, _, catalog) = widget.source, HomeRow.find(widget.source, in: store.addons) == nil {
            return "\(catalog) (\(addon))"
        }
        return WidgetStore.sourceName(widget.source, addons: store.addons)
    }

    /// Addony z balíku, které zatím nejsou nainstalované.
    private func missing(_ bundle: WidgetBundle) -> [(id: String, url: String)] {
        let installed = Set(store.addons.map(\.manifest.id))
        let needed = Set(bundle.widgets.filter { selected.contains($0.id) }.compactMap { widget -> String? in
            if case let .catalog(id, _, _) = widget.source { return id }
            return nil
        })
        return (bundle.addons ?? [:]).filter { needed.contains($0.key) && !installed.contains($0.key) }
            .map { ($0.key, $0.value) }.sorted { $0.id < $1.id }
    }

    @ViewBuilder
    private func previewList(_ bundle: WidgetBundle) -> some View {
        let toInstall = missing(bundle)
        EditorCard(padding: 0) {
            VStack(spacing: 0) {
                ForEach(Array(bundle.widgets.enumerated()), id: \.element.id) { index, widget in
                    if index > 0 { Divider().padding(.leading, 60) }
                    Button {
                        if selected.contains(widget.id) { selected.remove(widget.id) } else { selected.insert(widget.id) }
                    } label: {
                        HStack(spacing: 14) {
                            RadioMark(on: selected.contains(widget.id))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(name(widget)).font(.headline)
                                Text(widget.style.name).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(16)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        if !toInstall.isEmpty {
            EditorCard {
                Label("Nainstalují se addony", systemImage: "puzzlepiece.extension").font(.headline)
                ForEach(toInstall, id: \.id) { addon in
                    Text(URL(string: addon.url)?.host() ?? addon.id).font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        Button {
            Task { await install(bundle) }
        } label: {
            Label("Importovat \(widgetCount(selected.count))", systemImage: "square.and.arrow.down")
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 52)
        }
        .buttonStyle(.glassProminent)
        .disabled(busy || selected.isEmpty)
    }

    private func preview() async {
        busy = true
        defer { busy = false }
        error = nil
        bundle = nil
        do {
            let data: Data
            if mode == .url {
                guard let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
                      ["http", "https"].contains(url.scheme?.lowercased()) else { throw AddonError.invalidURL }
                let (body, response) = try await URLSession.shared.data(from: url)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    throw AddonError.badStatus(http.statusCode)
                }
                data = body
            } else {
                data = Data(text.utf8)
            }
            let parsed = try WidgetBundle.parse(data)
            guard !parsed.widgets.isEmpty else {
                error = "Soubor neobsahuje žádné widgety."
                return
            }
            bundle = parsed
            selected = Set(parsed.widgets.map(\.id))
        } catch is DecodingError {
            error = "Tohle nevypadá jako export widgetů z Fuze."
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func install(_ bundle: WidgetBundle) async {
        busy = true
        defer { busy = false }
        var failed: [String] = []
        for addon in missing(bundle) {
            do { try await store.add(addon.url) } catch { failed.append(URL(string: addon.url)?.host() ?? addon.id) }
        }
        widgets.append(bundle.widgets.filter { selected.contains($0.id) }, addons: store.addons)
        if failed.isEmpty {
            dismiss()
        } else {
            error = "Widgety jsou přidané, ale tyto addony se nepodařilo nainstalovat: \(failed.joined(separator: ", "))."
        }
    }
}

private struct WidgetTile: View {
    @Environment(AddonStore.self) private var store
    @Environment(WidgetStore.self) private var widgets
    let widget: HomeWidget

    var body: some View {
        WidgetData(source: widget.source, mediaType: widget.mediaType, content: tile)
    }

    private func tile(_ state: WidgetState) -> some View {
            let urls = state.items.prefix(4).map { $0.preview.poster.flatMap(URL.init(string:)) }
            return VStack(spacing: 3) {
                HStack(spacing: 3) { cell(urls, 0); cell(urls, 1) }
                HStack(spacing: 3) { cell(urls, 2); cell(urls, 3) }
            }
            .overlay {
                // Mlha nahoře pod názvem a dole jako u Fusion.
                LinearGradient(stops: [.init(color: Color(white: 0.22).opacity(0.92), location: 0),
                                       .init(color: Color(white: 0.22).opacity(0.55), location: 0.22),
                                       .init(color: .clear, location: 0.48),
                                       .init(color: .clear, location: 0.68),
                                       .init(color: Color(white: 0.22).opacity(0.75), location: 1)],
                               startPoint: .top, endPoint: .bottom)
            }
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(widgets.title(widget, addons: store.addons)).font(.headline).lineLimit(2)
                    Text(state.row == nil && isCatalog ? "Addon není dostupný" : widget.style.name)
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(14)
            }
            .aspectRatio(0.72, contentMode: .fit)
            .clipShape(.rect(cornerRadius: 22))
    }

    private var isCatalog: Bool {
        if case .catalog = widget.source { return true }
        return false
    }

    private func cell(_ urls: [URL?], _ index: Int) -> some View {
        Color.white.opacity(0.06)
            .overlay {
                if index < urls.count { RemoteImage(url: urls[index]) }
            }
            .clipped()
    }
}

/// Úprava existujícího widgetu: změny se drží v konceptu a uloží až tlačítkem Uložit.
private struct WidgetSettingsView: View {
    @Environment(AddonStore.self) private var store
    @Environment(WidgetStore.self) private var widgets
    @Environment(\.dismiss) private var dismiss
    let widgetID: String

    @State private var title = ""
    @State private var style: WidgetStyle = .classic
    @State private var source: WidgetSource?
    /// Vybírá se z katalogů addonů (zdroj může být zatím nil).
    @State private var catalogMode = false
    /// Jen filmy / seriály u Můj seznam a Pokračovat ve sledování.
    @State private var mediaType: String?
    @State private var loaded = false
    @State private var choosingStyle = false

    private var widget: HomeWidget? { widgets.widgets(store.addons).first { $0.id == widgetID } }

    private var isCatalog: Bool { catalogMode }

    private var hasChanges: Bool {
        guard let widget else { return false }
        let name = title.trimmingCharacters(in: .whitespaces)
        return name != (widget.title ?? "") || style != widget.style || source != widget.source
            || (isCatalog ? nil : mediaType) != widget.mediaType
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Spacer()
                    sourceMenu
                }

                HStack(spacing: 10) {
                    HStack(spacing: 10) {
                        Text("Aa").foregroundStyle(.secondary)
                        TextField(source.map { WidgetStore.sourceName($0, addons: store.addons) } ?? "Název widgetu",
                                  text: $title)
                        if !title.isEmpty {
                            Button("Smazat název", systemImage: "xmark.circle.fill") { title = "" }
                                .labelStyle(.iconOnly)
                                .foregroundStyle(.secondary)
                                .buttonStyle(.plain)
                        }
                    }
                    .font(.body)
                    .editorPill(horizontal: 16, vertical: 11)

                    Button {
                        choosingStyle = true
                    } label: {
                        Label("Styl", systemImage: "rectangle.split.2x1")
                            .font(.subheadline.weight(.semibold))
                            .editorPill(horizontal: 14, vertical: 11)
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(style.name)
                }

                Text("Styl: \(style.name)").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)

                if isCatalog {
                    CatalogPicker(picked: $source)
                } else if let source {
                    MediaTypePicker(source: source, selection: $mediaType)
                }
            }
            .padding()
        }
        .containerBackground(.clear, for: .navigation)
        .navigationTitle("Upravit widget")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Uložit") { save() }
                    .disabled(!hasChanges || source == nil)
            }
        }
        // Stejná stránka se styly jako při přidávání widgetu, výběr se propisuje do konceptu.
        .navigationDestination(isPresented: $choosingStyle) {
            StyleGallery(selected: $style, sample: sample)
                .containerBackground(.clear, for: .navigation)
                .navigationTitle("Vyber styl")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Hotovo") { choosingStyle = false }
                    }
                }
        }
        .onAppear {
            guard !loaded, let widget else { return }
            loaded = true
            title = widget.title ?? ""
            mediaType = widget.mediaType
            style = widget.style
            source = widget.source
            if case .catalog = widget.source { catalogMode = true }
        }
    }

    /// Náhledy stylů ukazují obsah tohoto widgetu, u rozkoukaných a seznamu první katalog.
    private var sample: WidgetSource {
        if case .catalog? = source, let source { return source }
        return HomeRow.all(store.addons).first?.source ?? source ?? .watchlist
    }

    private var sourceMenu: some View {
        Menu {
            Button("Katalogy addonů", systemImage: "square.3.layers.3d") {
                guard !catalogMode else { return }
                catalogMode = true
                // Vrátí původní katalog, pokud ho widget měl, jinak čeká na výběr.
                if case .catalog? = widget?.source { source = widget?.source } else { source = nil }
            }
            Button("Můj seznam", systemImage: "bookmark.fill") { catalogMode = false; source = .watchlist }
            Button("Pokračovat ve sledování", systemImage: "play.circle.fill") { catalogMode = false; source = .continueWatching }
            Menu {
                ForEach(ThematicCatalog.all, id: \.key) { list in
                    Button(list.label, systemImage: source == .thematic(key: list.key) ? "checkmark" : list.symbol) {
                        catalogMode = false
                        source = .thematic(key: list.key)
                    }
                }
            } label: {
                Label("Tematický seznam", systemImage: "sparkles.rectangle.stack")
            }
        } label: {
            Label("Změnit zdroj", systemImage: "arrow.up.arrow.down")
                .font(.subheadline.weight(.semibold))
                .editorPill()
        }
        .buttonStyle(.plain)
    }

    private func save() {
        guard let source else { return }
        let name = title.trimmingCharacters(in: .whitespaces)
        widgets.edit(store.addons) { list in
            guard let index = list.firstIndex(where: { $0.id == widgetID }) else { return }
            list[index].title = name.isEmpty ? nil : name
            list[index].style = style
            list[index].source = source
            if case .catalog = source { list[index].mediaType = nil } else { list[index].mediaType = mediaType }
        }
        dismiss()
    }
}
