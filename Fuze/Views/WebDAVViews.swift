import SwiftUI

private struct Folder: Hashable {
    let server: WebDAVServer
    let url: URL
    let title: String
}

struct WebDAVView: View {
    @Environment(WebDAVStore.self) private var store
    @State private var adding = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.servers) { server in
                    NavigationLink(value: Folder(server: server, url: server.url, title: server.name)) {
                        VStack(alignment: .leading) {
                            Text(server.name)
                            Text(server.url.host() ?? "").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { store.remove(at: $0) }
            }
            .overlay {
                if store.servers.isEmpty {
                    ContentUnavailableView("Žádný server", systemImage: "externaldrive",
                                           description: Text("Přidej WebDAV server tlačítkem +."))
                }
            }
            .navigationTitle("Soubory")
            .toolbar { Button("Přidat server", systemImage: "plus") { adding = true } }
            .navigationDestination(for: Folder.self) { WebDAVFolderView(folder: $0) }
            .sheet(isPresented: $adding) { AddServerView() }
        }
    }
}

private struct AddServerView: View {
    @Environment(WebDAVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var error: String?
    @State private var testing = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Název", text: $name)
                    TextField("https://server/slozka/", text: $address)
                        .keyboardType(.URL)
                    TextField("Uživatel", text: $username)
                    SecureField("Heslo", text: $password)
                } footer: {
                    if address.lowercased().hasPrefix("http://") {
                        Text("Přes http se heslo posílá nezašifrované.")
                    }
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Nový server")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Zrušit") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(testing ? "Ověřuji…" : "Přidat") { Task { await add() } }
                        .disabled(testing || address.isEmpty)
                }
            }
        }
    }

    private func add() async {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.hasSuffix("/") { text += "/" }
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()),
              let host = url.host() else {
            error = "Neplatná adresa."
            return
        }
        let server = WebDAVServer(name: name.isEmpty ? host : name, url: url, username: username, password: password)
        testing = true
        defer { testing = false }
        do {
            _ = try await WebDAVClient.list(url, server: server)
            if store.add(server) {
                dismiss()
            } else {
                error = "Server funguje, ale nepodařilo se ho uložit do Keychainu. Po restartu zmizí."
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct WebDAVFolderView: View {
    let folder: Folder
    @State private var files: [WebDAVFile] = []
    @State private var error: String?
    @State private var loaded = false
    @State private var playing: Playback?

    var body: some View {
        List(files.filter { $0.isFolder || $0.isVideo }) { file in
            if file.isFolder {
                NavigationLink(value: Folder(server: folder.server, url: file.url, title: file.name)) {
                    Label(file.name, systemImage: "folder")
                }
            } else {
                Button {
                    playing = Playback(webdav: file, server: folder.server, siblings: files)
                } label: {
                    Label {
                        VStack(alignment: .leading) {
                            Text(file.name)
                            if let size = file.size {
                                Text(size.formatted(.byteCount(style: .file))).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    } icon: {
                        Image(systemName: "film")
                    }
                }
                .tint(.primary)
            }
        }
        .overlay {
            if let error {
                ContentUnavailableView("Nelze načíst", systemImage: "wifi.exclamationmark", description: Text(error))
            } else if !loaded {
                ProgressView()
            } else if !files.contains(where: { $0.isFolder || $0.isVideo }) {
                ContentUnavailableView("Žádná videa", systemImage: "film.stack")
            }
        }
        .navigationTitle(folder.title)
        .task { if !loaded { await load() } }
        .refreshable { await load() }
        .fullScreenCover(item: $playing) { PlayerScreen(playback: $0) }
    }

    private func load() async {
        do {
            files = try await WebDAVClient.list(folder.url, server: folder.server)
            error = nil
        } catch {
            if Task.isCancelled { return }
            self.error = error.localizedDescription
        }
        loaded = true
    }
}

/// Pokračování souboru z domovské obrazovky.
struct WebDAVResumeView: View {
    @Environment(WebDAVStore.self) private var store
    let context: PlaybackContext
    @State private var playing: Playback?
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        List {
            Button(busy ? "Načítám…" : "Pokračovat", systemImage: "play.fill") { Task { await play() } }
                .disabled(busy)
            if let error { Text(error).foregroundStyle(.red) }
        }
        .navigationTitle(context.title)
        .fullScreenCover(item: $playing) { PlayerScreen(playback: $0) }
    }

    private func play() async {
        guard let url = URL(string: context.videoID), let server = store.server(for: url) else {
            error = "Server pro tento soubor už není nastavený."
            return
        }
        busy = true
        defer { busy = false }
        // Seznam složky je potřeba jen kvůli titulkům; bez něj se přehraje samotný soubor.
        let siblings = (try? await WebDAVClient.list(url.deletingLastPathComponent(), server: server)) ?? []
        let file = WebDAVFile(url: url, name: url.lastPathComponent, isFolder: false, size: nil)
        playing = Playback(webdav: file, server: server, siblings: siblings)
    }
}

extension Playback {
    init(webdav file: WebDAVFile, server: WebDAVServer, siblings: [WebDAVFile]) {
        let item = MetaPreview(id: file.url.absoluteString, type: WebDAVFile.type, name: file.name, poster: nil)
        self.init(file: file.url, headers: server.headers,
                  context: PlaybackContext(item: item, videoID: file.url.absoluteString, title: file.name),
                  subtitles: file.subtitles(in: siblings, server: server))
    }
}
