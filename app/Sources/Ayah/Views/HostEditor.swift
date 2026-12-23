import AyahCore
import SwiftUI

struct HostEditor: View {
    @State var host: Host
    let store: Store
    @State private var port = ""
    @State private var password = ""
    @State private var hadPassword = false
    @State private var tags = ""
    @State private var keys: [KeyInfo] = []
    @State private var saveFailed = false
    @Environment(\.dismiss) private var dismiss

    private var isNew: Bool { store.host(host.id) == nil }
    private var portValue: UInt16? { UInt16(port).flatMap { $0 > 0 ? $0 : nil } }
    private var isValid: Bool { !host.address.isEmpty && !host.user.isEmpty && portValue != nil }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Adresse", text: $host.address, prompt: Text("exemple.com ou 10.0.0.4"))
                    TextField("Port", text: $port)
                    TextField("Utilisateur", text: $host.user)
                    TextField("Nom", text: $host.label, prompt: Text(host.address.isEmpty ? "Facultatif" : host.address))
                }
                Section("Authentification") {
                    SecureField("Mot de passe", text: $password, prompt: Text(hadPassword ? "Enregistré dans le Trousseau" : "Demandé à la connexion"))
                    if hadPassword { Button("Oublier le mot de passe enregistré") { store.forgetPassword(host); hadPassword = false } }
                    ForEach(host.keyPaths, id: \.self) { path in
                        LabeledContent("Clé") {
                            HStack {
                                Text(keyName(path)).lineLimit(1).truncationMode(.middle)
                                Button("Retirer", systemImage: "minus.circle") { host.keyPaths.removeAll { $0 == path } }.labelStyle(.iconOnly).buttonStyle(.borderless)
                            }
                        }
                    }
                    Menu("Ajouter une clé") {
                        ForEach(store.enclaveKeys.filter { !host.keyPaths.contains($0.path) }) { key in
                            Button("\(key.name) (Secure Enclave)") { host.keyPaths.append(key.path) }
                        }
                        ForEach(keys.filter { !host.keyPaths.contains($0.path) }, id: \.path) { key in
                            Button(key.name) { host.keyPaths.append(key.path) }
                        }
                        Divider()
                        Button("Choisir un fichier…", action: chooseKey)
                    }
                    Toggle("Essayer les clés de l'agent SSH", isOn: $host.useAgent)
                    Toggle("Transférer l'agent au serveur", isOn: $host.forwardAgent)
                        .help("Un administrateur du serveur peut alors utiliser vos clés pendant la connexion.")
                }
                Section("Chemin") {
                    ForEach(Array(host.jumpIDs.enumerated()), id: \.offset) { index, id in
                        LabeledContent("Rebond \(index + 1)") {
                            HStack {
                                Text(store.host(id)?.name ?? "Hôte supprimé")
                                Button("Retirer", systemImage: "minus.circle") { host.jumpIDs.remove(at: index) }.labelStyle(.iconOnly).buttonStyle(.borderless)
                            }
                        }
                    }
                    Menu("Passer par un rebond") {
                        ForEach(store.hosts.filter { $0.id != host.id && !host.jumpIDs.contains($0.id) }) { other in
                            Button(other.name) { host.jumpIDs.append(other.id) }
                        }
                    }
                    TextField("Agent SSH", text: Binding(get: { host.agentSocket ?? "" }, set: { host.agentSocket = $0.isEmpty ? nil : $0 }), prompt: Text("Celui de macOS"))
                        .help("Socket d'un autre agent, par exemple celui qui gère votre YubiKey")
                    TextField("ProxyCommand", text: Binding(get: { host.proxyCommand ?? "" }, set: { host.proxyCommand = $0.isEmpty ? nil : $0 }), prompt: Text("Facultatif"))
                }
                Section("Organisation") {
                    TextField("Groupe", text: $host.group, prompt: Text("Production, Labo…"))
                    TextField("Tags", text: $tags, prompt: Text("Séparés par des virgules"))
                }
                Section {
                    TextField("Commande de départ", text: $host.startupCommand, prompt: Text("Shell habituel"))
                    Toggle("Garder les programmes pendant une coupure", isOn: Binding(get: { host.persists ?? true }, set: { host.persists = $0 }))
                } footer: {
                    Text("Vos programmes continuent sur le serveur, et Ayah les retrouve. tmux doit être installé sur le serveur ; Ayah le règle seul.").footnote()
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if saveFailed { Text("Le Trousseau a refusé le mot de passe.").foregroundStyle(.red) }
                Spacer()
                Button("Annuler") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Ajouter" : "Enregistrer", action: save).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!isValid)
            }
            .padding(14)
        }
        .frame(width: 500, height: 640)
        .onAppear {
            port = String(host.port)
            tags = host.tags.joined(separator: ", ")
            hadPassword = Secrets.exists(Secrets.passwordAccount(host))
            keys = listKeys()
        }
    }

    private func keyName(_ path: String) -> String {
        guard EnclaveKey.id(from: path) != nil else { return (path as NSString).abbreviatingWithTildeInPath }
        return store.enclaveKey(path).map { "\($0.name) (Secure Enclave)" } ?? "Clé d'un autre Mac"
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory() + "/.ssh")
        panel.showsHiddenFiles = true
        if panel.runModal() == .OK, let url = panel.url, !host.keyPaths.contains(url.path) { host.keyPaths.append(url.path) }
    }

    private func save() {
        host.port = portValue ?? 22
        host.address = host.address.trimmingCharacters(in: .whitespaces)
        host.group = host.group.trimmingCharacters(in: .whitespaces)
        host.tags = tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if !password.isEmpty, !Secrets.write(Secrets.passwordAccount(host), password) { saveFailed = true; return }
        store.save(host)
        dismiss()
    }
}

struct ImportView: View {
    let store: Store
    @State private var hosts: [ImportedHost]?
    @State private var chosen: Set<String> = []
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let error {
                    ContentUnavailableView("Lecture impossible", systemImage: "exclamationmark.triangle", description: Text(error))
                } else if let hosts, hosts.isEmpty {
                    ContentUnavailableView("Aucun hôte trouvé", systemImage: "doc", description: Text("~/.ssh/config est absent ou ne nomme aucun serveur. Un bloc « Host * » ne compte pas."))
                } else if let hosts {
                    List(hosts, id: \.alias) { host in
                        Toggle(isOn: Binding(get: { chosen.contains(host.alias) }, set: { if $0 { chosen.insert(host.alias) } else { chosen.remove(host.alias) } })) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(host.alias)
                                Text("\(host.user)@\(host.host):\(String(host.port))" + (host.jumps.isEmpty ? "" : " par \(host.jumps.joined(separator: ", "))"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                } else {
                    ProgressView("Lecture de ~/.ssh/config")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Text("Le fichier ~/.ssh/config ne sera pas modifié.").foregroundStyle(.secondary)
                Spacer()
                Button("Annuler") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Importer \(chosen.count)") {
                    store.merge((hosts ?? []).filter { chosen.contains($0.alias) })
                    dismiss()
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(chosen.isEmpty)
            }
            .padding(14)
        }
        .frame(width: 520, height: 460)
        .task {
            do {
                let found = try await importSshConfig(path: nil)
                hosts = found
                chosen = Set(found.map(\.alias))
            } catch { self.error = error.text }
        }
    }
}
