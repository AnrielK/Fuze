import SwiftUI

/// Torrenty: vestavěný klient v telefonu nebo TorBox.
struct TorrentSettingsView: View {
    @AppStorage(TorrentEngine.enabledKey) private var builtIn = true
    @AppStorage(TorrentEngine.sourceKey) private var source = TorrentEngine.Source.torbox.rawValue
    @AppStorage(PlaybackPreferences.autoPiPKey) private var autoPiP = true
    @AppStorage(TorrentEngine.vpnOnlyKey) private var vpnOnly = false
    @State private var vpnActive = TorrentEngine.isVPNActive
    @State private var cacheSize: Int64 = 0
    @State private var torbox = TorBox.isConfigured

    var body: some View {
        Form {
            Section {
                Toggle("Přehrávat torrenty v telefonu", isOn: $builtIn)
                    .disabled(!TorrentEngine.isAvailable)
            } header: {
                Text("Vestavěný klient")
            } footer: {
                Text(TorrentEngine.isAvailable
                     ? "Torrentové zdroje z doplňků (např. Torrentio) se stahují přímo v telefonu, jen ta část, kterou právě přehráváš. Stahuje se jen s otevřenou aplikací nebo v obrazu v obraze, bere baterii a data (na mobilních datech opatrně). Málo sdílené torrenty se můžou načítat dlouho. Nic se dál nesdílí a stažená data se po zavření přehrávače smažou."
                     : "Vestavěný klient v této verzi aplikace není (simulátor).")
            }

            Section {
                Toggle("Torrenty jen přes VPN", isOn: $vpnOnly)
                LabeledContent("VPN") {
                    Label(vpnActive ? "Zapnutá" : "Vypnutá", systemImage: vpnActive ? "lock.shield.fill" : "lock.open")
                        .foregroundStyle(vpnActive ? .green : .secondary)
                }
            } header: {
                Text("Pojistka")
            } footer: {
                Text("Bez zapnuté VPN se torrent v telefonu nespustí, a když VPN během přehrávání spadne, stahování se hned zastaví. Platí pro vestavěný klient (TorBox stahuje na svém serveru).")
            }
            .disabled(!TorrentEngine.isAvailable || !builtIn)

            Section {
                NavigationLink { TorBoxSettingsView() } label: {
                    LabeledContent("TorBox", value: torbox ? "Připojeno" : "Nepřipojeno")
                }
                if torbox && TorrentEngine.isAvailable && builtIn {
                    Picker("Přehrávat přes", selection: $source) {
                        ForEach(TorrentEngine.Source.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                }
            } header: {
                Text("Debrid služba")
            } footer: {
                Text("S placeným TorBoxem (API) se torrent stáhne na jejich server a telefon dostane rychlý odkaz.")
            }

            Section {
                Toggle("Obraz v obraze při odchodu na plochu", isOn: $autoPiP)
            } footer: {
                Text("Když během přehrávání odejdeš na plochu, video pokračuje v malém okně (a torrent se dál stahuje).")
            }

            Section {
                LabeledContent("Stažená data", value: ByteCountFormatter.string(fromByteCount: cacheSize, countStyle: .file))
                Button("Smazat stažená data", role: .destructive) {
                    try? FileManager.default.removeItem(at: TorrentEngine.dataDirectory)
                    cacheSize = 0
                }
                .disabled(cacheSize == 0)
            }
        }
        .navigationTitle("Torrenty")
        .task {
            while !Task.isCancelled {
                vpnActive = TorrentEngine.isVPNActive
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onAppear {
            torbox = TorBox.isConfigured
            cacheSize = Self.size(of: TorrentEngine.dataDirectory)
        }
    }

    private static func size(of url: URL) -> Int64 {
        guard let items = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in items {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }
}
