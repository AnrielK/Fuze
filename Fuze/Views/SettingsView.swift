import SwiftUI

struct SettingsView: View {
    @Environment(TMDBSettings.self) private var tmdb
    @State private var input = ""
    @State private var message: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink { AddonsView() } label: { Label("Addony", systemImage: "puzzlepiece.extension") }
                    NavigationLink { WebDAVView() } label: {
                        Label("Servery WebDAV", systemImage: "externaldrive.connected.to.line.below")
                    }
                }
                Section {
                    if tmdb.credential.isEmpty {
                        SecureField("API klíč nebo přístupový token", text: $input)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button(busy ? "Ověřuji…" : "Ověřit a uložit") { Task { await save() } }
                            .disabled(busy || input.isEmpty)
                    } else {
                        Label("Připojeno", systemImage: "checkmark.circle.fill")
                        Button("Odebrat klíč", role: .destructive) {
                            tmdb.remove()
                            message = nil
                        }
                    }
                    if let message { Text(message).font(.caption).foregroundStyle(.red) }
                } header: {
                    Text("TMDB metadata")
                } footer: {
                    Text("Klíč získáš zdarma na themoviedb.org v nastavení účtu v sekci API. Doplní popisy, obrázky, obsazení a názvy dílů.\n\nThis product uses the TMDB API but is not endorsed or certified by TMDB.")
                }
                Section {
                    LabeledContent("Verze", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                }
            }
            .navigationTitle("Nastavení")
        }
    }

    private func save() async {
        busy = true
        defer { busy = false }
        do {
            let stored = try await tmdb.save(input)
            input = ""
            message = stored ? nil : "Klíč funguje, ale nepodařilo se ho uložit. Po restartu ho zadej znovu."
        } catch {
            message = error.localizedDescription
        }
    }
}
