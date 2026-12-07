import SwiftUI

/// Profil: vlastní nastavení, widgety, addony, rozkoukané a účet Trakt.
struct Profile: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var color: Int

    static let palette: [Color] = [.blue, .orange, .green, .pink, .purple, .teal, .red, .yellow]
    var tint: Color { Self.palette[color % Self.palette.count] }
    var initial: String { name.first.map { String($0).uppercased() } ?? "?" }
}

/// Profily se přepínají výměnou uložených dat: data aktuálního profilu se odloží
/// a nahrají se data vybraného. Aplikace pak úložiště vytvoří znovu.
@MainActor
@Observable
final class ProfileStore {
    static let shared = ProfileStore()

    private static let listKey = "profiles"
    private static let currentKey = "currentProfile"
    static let selectAtLaunchKey = "profileSelectAtLaunch"

    /// Data v UserDefaults, která patří k profilu.
    static let userKeys = CloudSync.keys + PlaybackPreferences.keys + [
        "addonURLs", "traktWatched", "traktPlayback", "traktUser", "traktLastSync", "traktResolved",
    ]
    /// Data v Keychainu, která patří k profilu.
    static let secretKeys = ["addonURLs", "traktToken"]

    private(set) var profiles: [Profile]
    private(set) var currentID: UUID
    /// Při spuštění se má zobrazit výběr profilu.
    var needsSelection: Bool

    var current: Profile? { profiles.first { $0.id == currentID } }

    var selectAtLaunch = UserDefaults.standard.bool(forKey: ProfileStore.selectAtLaunchKey) {
        didSet { UserDefaults.standard.set(selectAtLaunch, forKey: Self.selectAtLaunchKey) }
    }

    private init() {
        var list = UserDefaults.standard.data(forKey: Self.listKey)
            .flatMap { try? JSONDecoder().decode([Profile].self, from: $0) } ?? []
        if list.isEmpty { list = [Profile(id: UUID(), name: "Ty", color: 0)] }
        let stored = UserDefaults.standard.string(forKey: Self.currentKey).flatMap(UUID.init(uuidString:))
        let current = list.first { $0.id == stored }?.id ?? list[0].id
        profiles = list
        currentID = current
        // Zobrazí se i s jediným profilem, aby šel přidat další.
        needsSelection = UserDefaults.standard.bool(forKey: Self.selectAtLaunchKey)
        persist()
    }

    private func persist() {
        UserDefaults.standard.set(try? JSONEncoder().encode(profiles), forKey: Self.listKey)
        UserDefaults.standard.set(currentID.uuidString, forKey: Self.currentKey)
    }

    // MARK: Úpravy

    @discardableResult
    func add(name: String) -> Profile {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = Profile(id: UUID(), name: trimmed.isEmpty ? "Profil \(profiles.count + 1)" : trimmed,
                              color: (profiles.map(\.color).max() ?? -1) + 1)
        profiles.append(profile)
        persist()
        return profile
    }

    func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[index].name = trimmed
        persist()
    }

    func delete(_ id: UUID) {
        guard id != currentID, profiles.count > 1 else { return }
        profiles.removeAll { $0.id == id }
        UserDefaults.standard.removeObject(forKey: Self.blobKey(id))
        Keychain.delete(Self.secretBlobKey(id))
        persist()
    }

    func move(from source: IndexSet, to destination: Int) {
        profiles.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    /// Přepne profil; obsah aplikace se pak vytvoří znovu.
    func select(_ id: UUID) {
        needsSelection = false
        guard id != currentID, profiles.contains(where: { $0.id == id }) else { return }
        save(currentID)
        load(id)
        currentID = id
        persist()
    }

    // MARK: Odložená data

    private static func blobKey(_ id: UUID) -> String { "profile.\(id.uuidString)" }
    private static func secretBlobKey(_ id: UUID) -> String { "profile.\(id.uuidString).secrets" }

    private func save(_ id: UUID) {
        var values: [String: Any] = [:]
        for key in Self.userKeys {
            if let value = UserDefaults.standard.object(forKey: key) { values[key] = value }
        }
        if let data = try? PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0) {
            UserDefaults.standard.set(data, forKey: Self.blobKey(id))
        }
        var secrets: [String: Data] = [:]
        for key in Self.secretKeys {
            if let value = Keychain.read(key) { secrets[key] = value }
        }
        if let data = try? JSONEncoder().encode(secrets) {
            _ = Keychain.write(data, for: Self.secretBlobKey(id))
        }
    }

    private func load(_ id: UUID) {
        for key in Self.userKeys { UserDefaults.standard.removeObject(forKey: key) }
        if let data = UserDefaults.standard.data(forKey: Self.blobKey(id)),
           let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            for (key, value) in values { UserDefaults.standard.set(value, forKey: key) }
        }
        for key in Self.secretKeys { Keychain.delete(key) }
        if let data = Keychain.read(Self.secretBlobKey(id)),
           let secrets = try? JSONDecoder().decode([String: Data].self, from: data) {
            for (key, value) in secrets { _ = Keychain.write(value, for: key) }
        }
    }
}

/// Kulatý obrázek profilu s iniciálou.
struct ProfileAvatar: View {
    let profile: Profile
    var size: CGFloat = 36

    var body: some View {
        Text(profile.initial)
            .font(.system(size: size * 0.45, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(profile.tint.gradient, in: .circle)
            .accessibilityHidden(true)
    }
}

/// Výběr profilu při spuštění.
struct ProfilePickerView: View {
    var body: some View { ProfileGallery() }
}

/// Mřížka profilů: výběr, přidání a podržením přejmenování nebo smazání.
/// Při spuštění bez tlačítka zavřít, z menu na domovské obrazovce s ním.
struct ProfileGallery: View {
    @Environment(ProfileStore.self) private var profiles
    @Environment(Ambient.self) private var ambient
    var onClose: (() -> Void)? = nil

    @State private var adding = false
    @State private var newName = ""
    @State private var renaming: Profile?
    @State private var renameText = ""

    /// Pevná velikost dlaždic, nejvýš tři vedle sebe, na střed.
    private var columns: [GridItem] {
        Array(repeating: GridItem(.fixed(92), spacing: 22), count: min(profiles.profiles.count + 1, 3))
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                Text(onClose == nil ? "Vítej zpět" : "Profily").font(.subheadline).foregroundStyle(.secondary)
                Text("Vyber svůj profil").font(.largeTitle.bold()).multilineTextAlignment(.center)
            }
            .padding(.top, 70)

            Spacer(minLength: 24)

            LazyVGrid(columns: columns, spacing: 24) {
                ForEach(Array(profiles.profiles.enumerated()), id: \.element.id) { index, profile in
                    Button {
                        withAnimation { profiles.select(profile.id) }
                        onClose?()
                    } label: {
                        tile(symbol: profile.id == profiles.currentID ? "person.crop.circle.fill" : "person.crop.circle",
                             title: profile.name, subtitle: index == 0 ? "Hlavní" : nil,
                             current: profile.id == profiles.currentID)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Přejmenovat", systemImage: "pencil") {
                            renameText = profile.name
                            renaming = profile
                        }
                        if profile.id != profiles.currentID {
                            Button("Smazat", systemImage: "trash", role: .destructive) {
                                withAnimation { profiles.delete(profile.id) }
                            }
                        }
                    }
                }
                Button {
                    newName = ""
                    adding = true
                } label: {
                    tile(symbol: "plus", title: "Přidat profil", subtitle: nil, current: false, dim: true)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 28)

            Text("Podržením profilu ho přejmenuješ nebo smažeš.")
                .font(.caption).foregroundStyle(.tertiary)
                .padding(.top, 28)

            Spacer(minLength: 24)

            VStack(spacing: 2) {
                Text("Fuze").font(.headline).foregroundStyle(.secondary)
                Text(Self.version).font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(GlassSheetBackground(url: ambient.url))
        .overlay(alignment: .topTrailing) {
            if let onClose {
                Button("Zavřít", systemImage: "xmark") { onClose() }
                    .labelStyle(.iconOnly)
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .padding(.trailing, 16)
                    .padding(.top, 8)
            }
        }
        .alert("Nový profil", isPresented: $adding) {
            TextField("Jméno", text: $newName)
            Button("Zrušit", role: .cancel) {}
            Button("Vytvořit") { profiles.add(name: newName) }
        } message: {
            Text("Nový profil začíná s čistým nastavením, widgety a addony.")
        }
        .alert("Přejmenovat profil", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Jméno", text: $renameText)
            Button("Zrušit", role: .cancel) {}
            Button("Uložit") {
                if let renaming { profiles.rename(renaming.id, to: renameText) }
            }
        }
    }

    private func tile(symbol: String, title: String, subtitle: String?, current: Bool, dim: Bool = false) -> some View {
        VStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(.white.opacity(current ? 0.16 : 0.1))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(.white.opacity(current ? 0.35 : 0.08), lineWidth: current ? 1.5 : 1))
                .frame(width: 84, height: 84)
                .overlay {
                    Image(systemName: symbol)
                        .font(.system(size: dim ? 26 : 34, weight: dim ? .light : .regular))
                        .foregroundStyle(.secondary)
                }
            VStack(spacing: 1) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(dim ? .secondary : .primary)
                    .lineLimit(1).minimumScaleFactor(0.8)
                // Stejná výška pod všemi dlaždicemi, aby jména byla v jedné řadě.
                Text(subtitle ?? " ").font(.caption).foregroundStyle(.secondary)
            }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    private static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "v\(short) (\(build))"
    }
}
