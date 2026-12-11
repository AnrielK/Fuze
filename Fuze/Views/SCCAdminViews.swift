import SwiftUI

/// Nastavení → Stream Cinema: přihlášení k databázi (stejný účet jako iOS-SCC).
struct SCCAccountView: View {
    @Environment(AddonStore.self) private var store
    @State private var account = SCCAccount.shared
    @State private var username = ""
    @State private var password = ""
    @State private var registering = false
    @State private var working = false
    @State private var error: String?

    var body: some View {
        @Bindable var account = account
        Form {
            Section {
                TextField("https://…", text: $account.server)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("Server")
            } footer: {
                Text("Adresa scc-api. Bez vyplnění se použije server doplňku Stream Cinema.")
            }

            if let user = account.user {
                Section {
                    LabeledContent("Uživatel", value: user.username)
                    LabeledContent("Role", value: user.role.title)
                    Button("Odhlásit", role: .destructive) {
                        Task { await account.signOut() }
                    }
                } footer: {
                    Text(user.role >= .editor
                         ? "U titulu, který v databázi chybí, najdeš v detailu místo Přehrát tlačítko Přidat do databáze."
                         : "Přidávat do databáze může role Editor nebo Admin. Roli mění admin.")
                }
            } else {
                Section {
                    TextField("Uživatelské jméno", text: $username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Heslo", text: $password)
                        .textContentType(registering ? .newPassword : .password)
                    Button {
                        Task { await signIn() }
                    } label: {
                        HStack {
                            Text(registering ? "Vytvořit účet" : "Přihlásit")
                            if working { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(working || username.isEmpty || password.isEmpty)
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let error { Text(error).foregroundStyle(.red) }
                        Button(registering ? "Už mám účet" : "Nemám účet – vytvořit") { registering.toggle() }
                            .font(.footnote)
                    }
                }
            }
        }
        .navigationTitle("Stream Cinema")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if account.server.isEmpty, let server = SCCAccount.serverFromAddons(store.urls) {
                account.server = server
            }
        }
        .task { await account.refreshUser() }
    }

    private func signIn() async {
        working = true
        error = nil
        defer { working = false }
        do {
            try await account.signIn(username: username.trimmingCharacters(in: .whitespaces),
                                     password: password, register: registering)
            password = ""
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Průběh importu z TMDB do databáze (skleněné okno jako zdroje).
struct SCCImportSheet: View {
    let title: String
    let tmdbID: Int
    let series: Bool
    var onDone: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String] = []
    @State private var progress: Double?
    @State private var finished: String?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Group {
                    if finished != nil {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    } else if error != nil {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    } else {
                        ProgressView()
                    }
                }
                .font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(finished != nil ? "Přidáno do databáze" : error != nil ? "Import se nezdařil" : "Přidávám do databáze")
                        .font(.headline)
                    Text(title).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if let progress, finished == nil, error == nil {
                ProgressView(value: progress)
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(lines.suffix(6).enumerated()), id: \.offset) { _, line in
                    Text(line).font(.footnote).foregroundStyle(.secondary)
                }
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            }
            Spacer(minLength: 0)
            Button {
                dismiss()
            } label: {
                Text(finished != nil || error != nil ? "Hotovo" : "Zavřít")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity, minHeight: 42)
                    .background(.white, in: .rect(cornerRadius: 13))
            }
            .buttonStyle(.plain)
        }
        .padding(24)
        .task { await run() }
    }

    private func run() async {
        do {
            for try await event in SCCAccount.shared.importFromTMDB(tmdbID: tmdbID, series: series) {
                if let message = event.message { lines.append(message) }
                if let done = event.raw["done"] as? Double, let total = event.raw["total"] as? Double, total > 0 {
                    progress = done / total
                }
                switch event.step {
                case "done":
                    var summary = event.raw["status"] as? String == "updated" ? "Aktualizováno" : "Vloženo"
                    if let seasons = event.raw["seasons"] as? Int, let episodes = event.raw["episodes"] as? Int {
                        summary += " · \(seasons) řad, \(episodes) dílů"
                    }
                    lines.append(summary)
                    finished = event.id
                    if let id = event.id { onDone(id) }
                case "error":
                    error = event.message ?? "Neznámá chyba"
                default:
                    break
                }
            }
            if finished == nil && error == nil { error = "Spojení se serverem skončilo před dokončením." }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}
