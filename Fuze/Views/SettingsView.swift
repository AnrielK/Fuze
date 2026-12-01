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
                    NavigationLink { ImageCacheSettingsView() } label: {
                        Label("Mezipaměť obrázků", systemImage: "photo.stack")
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

/// Nastavení kvality a mezipaměti obrázků.
struct ImageCacheSettingsView: View {
    @AppStorage(ImageCache.qualityKey) private var quality = ImageQuality.balanced.rawValue
    @AppStorage(ImageCache.sizeKey) private var sizeMB = 200
    @AppStorage(ImageCache.daysKey) private var days = 3
    @State private var usage: Int?

    var body: some View {
        Form {
            Section {
                NavigationLink {
                    ChoiceList(title: "Kvalita obrázků", options: ImageQuality.allCases.map { ($0.rawValue, $0.name) },
                               selection: $quality)
                } label: {
                    LabeledContent("Kvalita obrázků", value: ImageQuality(rawValue: quality)?.name ?? "")
                }
            } footer: {
                Text("Vyvážená volí vhodnou velikost pro tento displej a od vysoké se většinou nedá rozeznat. Úspora dat stahuje ještě menší obrázky.")
            }
            Section {
                NavigationLink {
                    ChoiceList(title: "Velikost na disku", options: [100, 200, 500, 1024].map { ($0, Self.size($0)) },
                               selection: $sizeMB)
                } label: {
                    LabeledContent("Velikost na disku", value: Self.size(sizeMB))
                }
            } footer: {
                Text("Kolik místa smí zabrat uložené plakáty a pozadí. Po dosažení limitu se nejstarší obrázky smažou automaticky.")
            }
            Section {
                NavigationLink {
                    ChoiceList(title: "Uchovat obrázky", options: [1, 3, 7, 30].map { ($0, Self.days($0)) },
                               selection: $days)
                } label: {
                    LabeledContent("Uchovat obrázky", value: Self.days(days))
                }
            } footer: {
                Text("Jak dlouho zůstanou obrázky uložené, než se stáhnou znovu. Delší doba zrychlí aplikaci na pomalém připojení, kratší dřív ukáže změněné obrázky.")
            }
            Section {
                LabeledContent("Využito") {
                    if let usage {
                        Text(Int64(usage), format: .byteCount(style: .file))
                    } else {
                        ProgressView()
                    }
                }
                Button("Vymazat mezipaměť obrázků", role: .destructive) {
                    Task.detached {
                        ImageCache.shared.clear()
                        await refresh()
                    }
                }
            } footer: {
                Text("Po vymazání se obrázky podle potřeby stáhnou znovu.")
            }
        }
        .navigationTitle("Mezipaměť obrázků")
        .task { await refresh() }
        .onChange(of: sizeMB) { Task.detached { ImageCache.shared.trim(); await refresh() } }
        .onChange(of: days) { Task.detached { ImageCache.shared.trim(); await refresh() } }
    }

    private func refresh() async {
        let bytes = await Task.detached(priority: .utility) { ImageCache.shared.diskUsage() }.value
        await MainActor.run { usage = bytes }
    }

    private static func size(_ mb: Int) -> String { mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB" }

    private static func days(_ count: Int) -> String {
        switch count {
        case 1: "1 den"
        case 2...4: "\(count) dny"
        default: "\(count) dní"
        }
    }
}

/// Seznam voleb s fajfkou u vybrané.
private struct ChoiceList<Value: Hashable>: View {
    let title: String
    let options: [(Value, String)]
    @Binding var selection: Value
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            ForEach(options, id: \.0) { option in
                Button {
                    selection = option.0
                    dismiss()
                } label: {
                    HStack {
                        Text(option.1).foregroundStyle(.primary)
                        Spacer()
                        if selection == option.0 { Image(systemName: "checkmark").fontWeight(.semibold) }
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
