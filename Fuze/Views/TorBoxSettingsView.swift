import SwiftUI

/// TorBox: API klíč pro přehrávání torrentů (Torrentio a další doplňky s infoHash).
struct TorBoxSettingsView: View {
    @State private var keyInput = ""
    @State private var connected = TorBox.isConfigured
    @State private var account: String?
    @State private var loading = false
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                if connected {
                    LabeledContent("API klíč", value: "Uložený")
                    if let account { LabeledContent("Účet", value: account) }
                    Button("Odebrat klíč", role: .destructive) {
                        TorBox.apiKey = nil
                        connected = false
                        account = nil
                    }
                } else {
                    SecureField("API klíč TorBox", text: $keyInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(loading ? "Ověřuji…" : "Ověřit a uložit") { Task { await save() } }
                        .disabled(loading || keyInput.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let message { Text(message).font(.fuzeMeta).foregroundStyle(.red) }
            } header: {
                Text("API klíč")
            } footer: {
                Text("Účet si založíš na torbox.app (bezplatný plán stačí na vyzkoušení, má málo míst a stažení měsíčně). Klíč najdeš v Settings → API Key. Uloží se do Keychainu.")
            }

            Section {
                Link("Otevřít torbox.app", destination: URL(string: "https://torbox.app/settings")!)
            } footer: {
                Text("Se zadaným klíčem Fuze přehraje i torrentové zdroje z doplňků (např. Torrentio): torrent stáhne TorBox na svůj server a telefon dostane obyčejný odkaz, k torrentové síti se nepřipojuje. Zdroje, které TorBox už má, mají ⚡ a hrají hned; ostatní se nejdřív stáhnou.")
            }
        }
        .navigationTitle("TorBox")
        .task {
            if connected, account == nil { account = try? await TorBox.verify(TorBox.apiKey ?? "") }
        }
    }

    private func save() async {
        let key = keyInput.trimmingCharacters(in: .whitespaces)
        loading = true
        defer { loading = false }
        do {
            account = try await TorBox.verify(key)
            TorBox.apiKey = key
            connected = true
            keyInput = ""
            message = nil
        } catch {
            message = error.localizedDescription
        }
    }
}
