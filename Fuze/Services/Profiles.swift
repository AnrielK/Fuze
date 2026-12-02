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
        needsSelection = UserDefaults.standard.bool(forKey: Self.selectAtLaunchKey) && list.count > 1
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
    @Environment(ProfileStore.self) private var profiles

    var body: some View {
        VStack(spacing: 32) {
            Text("Kdo se dívá?").font(.largeTitle.bold())
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 24)], spacing: 28) {
                ForEach(profiles.profiles) { profile in
                    Button { withAnimation { profiles.select(profile.id) } } label: {
                        VStack(spacing: 10) {
                            ProfileAvatar(profile: profile, size: 88)
                            Text(profile.name).font(.headline).foregroundStyle(.white)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }
}
