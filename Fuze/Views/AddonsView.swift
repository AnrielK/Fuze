import SwiftUI

struct AddonsView: View {
    @Environment(AddonStore.self) private var store
    @State private var input = ""
    @State private var error: String?
    @State private var adding = false

    var body: some View {
        NavigationStack {
            List {
                Section("Přidat addon") {
                    TextField("https://…/manifest.json", text: $input)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(adding ? "Přidávám…" : "Přidat") { Task { await add() } }
                        .disabled(adding || input.isEmpty)
                    if let error { Text(error).font(.caption).foregroundStyle(.red) }
                }
                Section("Nainstalované") {
                    ForEach(store.urls, id: \.self) { base in
                        VStack(alignment: .leading, spacing: 4) {
                            let addon = store.addons.first { $0.base == base }
                            // Adresa může obsahovat token, proto se zobrazuje jen server.
                            Text(addon?.manifest.name ?? URL(string: base)?.host() ?? "Addon")
                            if let failure = store.failures[base] {
                                Text(failure).font(.caption).foregroundStyle(.red)
                            } else if let description = addon?.manifest.description {
                                Text(description).font(.caption).foregroundStyle(.secondary)
                            } else if addon == nil && store.isLoading {
                                Text("Načítám…").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onDelete { offsets in
                        offsets.map { store.urls[$0] }.forEach(store.remove)
                    }
                }
            }
            .navigationTitle("Addony")
            .refreshable { await store.reload() }
        }
    }

    private func add() async {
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
