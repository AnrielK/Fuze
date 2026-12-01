import SwiftUI
import UniformTypeIdentifiers

private enum EditorRoute: Hashable {
    case settings(String)
    case styles
    case new(WidgetStyle)
}

struct WidgetEditorView: View {
    @Environment(AddonStore.self) private var store
    @Environment(WidgetStore.self) private var widgets
    @Environment(\.dismiss) private var dismiss
    @State private var path: [EditorRoute] = []
    @State private var importing = false
    @State private var confirmRemoveAll = false
    @State private var message: String?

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
                    ShareLink(item: WidgetExport(data: widgets.exportData(store.addons)),
                              preview: SharePreview("Widgety Fuze")) {
                        actionLabel("Exportovat", "square.and.arrow.up")
                    }
                    .buttonStyle(.plain)
                    actionButton("Importovat", "square.and.arrow.down") { importing = true }
                }
                .padding()
                if let message { Text(message).font(.caption).foregroundStyle(.secondary).padding(.horizontal) }
            }
            .background(Color.fuzeBackground)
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
                case .styles: ChooseStyleView()
                case .new(let style): NewWidgetView(style: style) { path = [] }
                }
            }
            .confirmationDialog("Odebrat všechny widgety?", isPresented: $confirmRemoveAll, titleVisibility: .visible) {
                Button("Odebrat vše", role: .destructive) {
                    withAnimation { widgets.edit(store.addons) { $0.removeAll() } }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
                do {
                    let url = try result.get()
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    try widgets.importData(Data(contentsOf: url))
                    message = "Widgety jsou naimportované."
                } catch {
                    message = "Import se nepovedl: \(error.localizedDescription)"
                }
            }
        }
    }

    private func actionButton(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { actionLabel(title, symbol) }.buttonStyle(.plain)
    }

    private func actionLabel(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .frame(width: 38, height: 38)
                .background(.white.opacity(0.1), in: .circle)
            Text(title).font(.subheadline.weight(.semibold)).multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(.white.opacity(0.06), in: .capsule)
    }
}

/// Dlaždice s koláží prvních čtyř plakátů.
private struct WidgetTile: View {
    @Environment(AddonStore.self) private var store
    @Environment(WidgetStore.self) private var widgets
    let widget: HomeWidget

    var body: some View {
        WidgetData(source: widget.source, content: tile)
    }

    private func tile(_ state: WidgetState) -> some View {
            let urls = state.items.prefix(4).map { $0.preview.poster.flatMap(URL.init(string:)) }
            return VStack(spacing: 3) {
                HStack(spacing: 3) { cell(urls, 0); cell(urls, 1) }
                HStack(spacing: 3) { cell(urls, 2); cell(urls, 3) }
            }
            .overlay {
                LinearGradient(colors: [.black.opacity(0.75), .clear], startPoint: .top, endPoint: .center)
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

private struct WidgetSettingsView: View {
    @Environment(AddonStore.self) private var store
    @Environment(WidgetStore.self) private var widgets
    @Environment(\.dismiss) private var dismiss
    let widgetID: String

    private var widget: HomeWidget? { widgets.widgets(store.addons).first { $0.id == widgetID } }

    var body: some View {
        Form {
            if let widget {
                Section("Název") {
                    TextField(WidgetStore.sourceName(widget.source, addons: store.addons),
                              text: Binding(get: { widget.title ?? "" },
                                            set: { value in update { $0.title = value.isEmpty ? nil : value } }))
                }
                Section("Zdroj") {
                    Text(WidgetStore.sourceName(widget.source, addons: store.addons))
                }
                Section("Vzhled") {
                    Picker("Styl", selection: Binding(get: { widget.style }, set: { value in update { $0.style = value } })) {
                        ForEach(WidgetStyle.allCases) { style in
                            VStack(alignment: .leading) {
                                Text(style.name)
                                Text(style.summary).font(.caption).foregroundStyle(.secondary)
                            }
                            .tag(style)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                Section {
                    Button("Odebrat widget", role: .destructive) {
                        widgets.edit(store.addons) { $0.removeAll { $0.id == widgetID } }
                        dismiss()
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.fuzeBackground)
        .navigationTitle("Upravit widget")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func update(_ change: (inout HomeWidget) -> Void) {
        widgets.edit(store.addons) { list in
            if let index = list.firstIndex(where: { $0.id == widgetID }) { change(&list[index]) }
        }
    }
}

private struct ChooseStyleView: View {
    @Environment(AddonStore.self) private var store

    var body: some View {
        // Náhledy používají první katalog, aby bylo vidět, jak bude styl vypadat s opravdovými plakáty.
        let sample = HomeRow.all(store.addons).first?.source ?? .watchlist
        WidgetData(source: sample, content: list)
            .background(Color.fuzeBackground)
            .navigationTitle("Vyber styl")
            .navigationBarTitleDisplayMode(.inline)
    }

    private func list(_ state: WidgetState) -> some View {
            ScrollView {
                VStack(spacing: 14) {
                    ForEach(WidgetStyle.allCases) { style in
                        NavigationLink(value: EditorRoute.new(style)) {
                            VStack(alignment: .leading, spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(style.name).font(.headline)
                                    Text(style.summary).font(.caption).foregroundStyle(.secondary)
                                }
                                StylePreview(style: style, items: state.items.map(\.preview))
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.white.opacity(0.06), in: .rect(cornerRadius: 22))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding()
            }
    }
}

private struct NewWidgetView: View {
    @Environment(AddonStore.self) private var store
    @Environment(WidgetStore.self) private var widgets
    let style: WidgetStyle
    let onAdded: () -> Void

    @State private var title = ""
    @State private var source: WidgetSource?

    var body: some View {
        Form {
            Section {
                TextField("Název (nepovinné)", text: $title)
            } footer: {
                Text("Styl: \(style.name)")
            }
            Section("Knihovna") {
                choice("Můj seznam", .watchlist)
                choice("Pokračovat ve sledování", .continueWatching)
            }
            ForEach(store.addons) { addon in
                let rows = addon.manifest.catalogs.filter { !$0.requiresInput }.map { HomeRow(addon: addon, catalog: $0) }
                if !rows.isEmpty {
                    Section(addon.manifest.name) {
                        ForEach(rows) { row in choice(row.title, row.source, detail: row.subtitle) }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.fuzeBackground)
        .navigationTitle("Nový widget")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Přidat") {
                    guard let source else { return }
                    let name = title.trimmingCharacters(in: .whitespaces)
                    widgets.edit(store.addons) {
                        $0.append(HomeWidget(style: style, source: source, title: name.isEmpty ? nil : name))
                    }
                    onAdded()
                }
                .disabled(source == nil)
            }
        }
    }

    private func choice(_ label: String, _ value: WidgetSource, detail: String? = nil) -> some View {
        Button {
            source = value
        } label: {
            HStack {
                VStack(alignment: .leading) {
                    Text(label)
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                if source == value { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .contentShape(.rect)
        }
        .tint(.primary)
    }
}
