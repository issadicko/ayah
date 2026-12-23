import AyahCore
import SwiftUI

// MARK: Tunnels

struct TunnelsView: View {
    let store: Store
    @State private var edited: Edited?
    @Environment(\.chrome) private var chrome

    struct Edited: Identifiable {
        var hostID: UUID?
        var tunnel: Tunnel
        var isNew: Bool
        var id: UUID { tunnel.id }
    }

    private var rows: [(Host, Tunnel)] { store.hosts.flatMap { host in host.tunnels.map { (host, $0) } } }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Tunnels", subtitle: "Un tunnel relie un port de ce Mac à un service du serveur, ou l'inverse.") {
                Button("Nouveau tunnel") { edited = Edited(hostID: store.hosts.first?.id, tunnel: Tunnel(), isNew: true) }.disabled(store.hosts.isEmpty)
            }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(rows, id: \.1.id) { host, tunnel in
                        TunnelRow(host: host, tunnel: tunnel, session: store.session(host.id)) {
                            edited = Edited(hostID: host.id, tunnel: tunnel, isNew: false)
                        } delete: {
                            store.session(host.id).stopTunnel(tunnel.id)
                            var host = host
                            host.tunnels.removeAll { $0.id == tunnel.id }
                            store.save(host)
                        }
                        Rectangle().fill(chrome.line).frame(height: 1)
                    }
                }
                .padding(.horizontal, 24)
            }
            .overlay { if rows.isEmpty { Text(store.hosts.isEmpty ? "Ajoutez d'abord un hôte." : "Aucun tunnel. Exemple : ouvrir la base distante 5432 sur ce Mac.").foregroundStyle(chrome.dim) } }
        }
        .sheet(item: $edited) { TunnelEditor(edited: $0, store: store) }
    }
}

private struct TunnelRow: View {
    let host: Host
    let tunnel: Tunnel
    let session: HostSession
    let edit: () -> Void
    let delete: () -> Void
    @Environment(\.chrome) private var chrome

    var body: some View {
        let forward = session.forwards[tunnel.id]
        HStack(spacing: 12) {
            HostBadge(host: host)
            VStack(alignment: .leading, spacing: 2) {
                Text(tunnel.name.isEmpty ? tunnel.summary : tunnel.name)
                Text(tunnel.name.isEmpty ? "par \(host.name)" : "\(tunnel.summary), par \(host.name)").font(.caption).foregroundStyle(chrome.dim)
                if let error = session.tunnelErrors[tunnel.id] { Text(error).font(.caption).foregroundStyle(chrome.red) }
                if session.question != nil { Text("Ouvrez un terminal sur \(host.name) pour répondre à sa question.").font(.caption).foregroundStyle(chrome.yellow) }
            }
            Spacer()
            if let forward {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let stats = forward.stats()
                    Text("\(stats.active) connexions, ↑ \(fileSize(stats.bytesUp)) ↓ \(fileSize(stats.bytesDown))").font(.caption.monospacedDigit()).foregroundStyle(chrome.dim)
                }
            }
            Toggle("Actif", isOn: Binding(get: { forward != nil }, set: { on in
                if on { Task { await session.startTunnel(tunnel) } } else { session.stopTunnel(tunnel.id) }
            }))
            .toggleStyle(.switch).labelsHidden().accessibilityLabel("Activer \(tunnel.summary)")
            Menu { Button("Modifier…", action: edit); Button("Supprimer", role: .destructive, action: delete) } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
        .padding(.vertical, 11)
    }

}

private struct TunnelEditor: View {
    @State var edited: TunnelsView.Edited
    let store: Store
    @State private var bindPort = ""
    @State private var targetPort = ""
    @Environment(\.dismiss) private var dismiss

    private var isValid: Bool {
        guard edited.hostID != nil, (UInt16(bindPort) ?? 0) > 0 else { return false }
        return edited.tunnel.kind == .socks || ((UInt16(targetPort) ?? 0) > 0 && !edited.tunnel.targetHost.isEmpty)
    }

    private var explanation: String {
        switch edited.tunnel.kind {
        case .local: "Une app de ce Mac se connecte au port local. Le serveur joint la cible à sa place."
        case .remote: "Un programme du serveur se connecte à son port. Ce Mac joint la cible à sa place."
        case .socks: "Un navigateur réglé sur ce proxy navigue depuis le serveur."
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Picker("Hôte", selection: $edited.hostID) { ForEach(store.hosts) { Text($0.name).tag(Optional($0.id)) } }.disabled(!edited.isNew)
                Section {
                    Picker("Type", selection: $edited.tunnel.kind) { ForEach(Tunnel.Kind.allCases, id: \.self) { Text($0.title) } }.pickerStyle(.segmented)
                    TextField("Nom", text: $edited.tunnel.name, prompt: Text("Facultatif"))
                    TextField(edited.tunnel.kind == .remote ? "Port du serveur" : "Port de ce Mac", text: $bindPort)
                    if edited.tunnel.kind != .socks {
                        TextField("Cible", text: $edited.tunnel.targetHost)
                        TextField("Port de la cible", text: $targetPort)
                    }
                    Toggle("Démarrer dès que l'hôte est connecté", isOn: $edited.tunnel.autoStart)
                } footer: { Text(explanation).foregroundStyle(.secondary) }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Annuler") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Enregistrer", action: save).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!isValid)
            }
            .padding(14)
        }
        .frame(width: 440, height: 400)
        .onAppear { (bindPort, targetPort) = (String(edited.tunnel.bindPort), String(edited.tunnel.targetPort)) }
    }

    private func save() {
        guard let id = edited.hostID, var host = store.host(id) else { return }
        edited.tunnel.bindPort = UInt16(bindPort) ?? 0
        edited.tunnel.targetPort = UInt16(targetPort) ?? 0
        let session = store.session(id)
        let wasActive = session.forwards[edited.tunnel.id] != nil
        session.stopTunnel(edited.tunnel.id)
        if let index = host.tunnels.firstIndex(where: { $0.id == edited.tunnel.id }) { host.tunnels[index] = edited.tunnel } else { host.tunnels.append(edited.tunnel) }
        store.save(host)
        if wasActive { Task { [tunnel = edited.tunnel] in await session.startTunnel(tunnel) } }
        dismiss()
    }
}

// MARK: Snippets

struct SnippetsView: View {
    let workspace: Workspace
    @State private var selection: UUID?
    @State private var draft = Snippet()
    @State private var targets: Set<UUID> = []
    @State private var results: [Result] = []
    @State private var isRunning = false
    @State private var confirming = false
    @Environment(\.chrome) private var chrome

    private var store: Store { workspace.store }

    private struct Result: Identifiable {
        let id: UUID
        let host: Host
        var output = ""
        var code: UInt32?
        var error: String?
        var isDone = false
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    Text("Snippets").font(.headline)
                    Spacer()
                    IconButton(symbol: "plus", help: "Nouveau snippet") {
                        let snippet = Snippet(name: "Nouveau snippet")
                        store.save(snippet)
                        selection = snippet.id
                    }
                }
                .padding(.leading, 16).padding(.trailing, 8).frame(height: 44)
                List(store.snippets, selection: $selection) { snippet in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(snippet.name).lineLimit(1)
                        Text(snippet.command.isEmpty ? "Vide" : snippet.command).font(.system(size: 11, design: .monospaced)).foregroundStyle(chrome.dim).lineLimit(1)
                    }
                    .padding(.vertical, 2)
                    .contextMenu { Button("Supprimer", role: .destructive) { if selection == snippet.id { selection = nil }; store.delete(snippet) } }
                }
                .scrollContentBackground(.hidden)
            }
            .frame(width: 230)
            Rectangle().fill(chrome.line).frame(width: 1)
            if selection != nil { detail } else {
                Text(store.snippets.isEmpty ? "Un snippet garde une commande que vous tapez souvent." : "Choisissez un snippet.")
                    .foregroundStyle(chrome.dim).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: selection) {
            draft = store.snippets.first { $0.id == selection } ?? Snippet()
            results = []
        }
        .onChange(of: draft) { if draft.id == selection, store.snippets.contains(where: { $0.id == draft.id && $0 != draft }) { store.save(draft) } }
    }

    private var detail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                TextField("Nom", text: $draft.name).textFieldStyle(.plain).font(.title2.weight(.semibold))
                TextEditor(text: $draft.command)
                    .font(.system(size: 12.5, design: .monospaced)).scrollContentBackground(.hidden)
                    .padding(8).frame(height: 110)
                    .background(chrome.sidebar, in: .rect(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(chrome.line))
                    .accessibilityLabel("Commande")
                Text("Lancer sur").font(.headline)
                hostChoices
                HStack {
                    Button(targets.count > 1 ? "Lancer sur \(targets.count) hôtes" : "Lancer") { if targets.count > 1 { confirming = true } else { run() } }
                        .buttonStyle(.borderedProminent).disabled(targets.isEmpty || draft.command.isEmpty || isRunning)
                    if isRunning { ProgressView().controlSize(.small) }
                }
                ForEach(results) { result($0) }
            }
            .padding(24).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
        }
        .confirmationDialog("Lancer sur \(targets.count) hôtes ?", isPresented: $confirming) {
            Button("Lancer", action: run)
        } message: { Text(draft.command.prefix(300)) }
    }

    private var hostChoices: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), alignment: .leading)], alignment: .leading, spacing: 8) {
            ForEach(store.hosts) { host in
                Toggle(host.name, isOn: Binding(get: { targets.contains(host.id) }, set: { if $0 { targets.insert(host.id) } else { targets.remove(host.id) } }))
                    .lineLimit(1)
            }
        }
    }

    private func result(_ r: Result) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                HostBadge(host: r.host, size: 20)
                Text(r.host.name).fontWeight(.medium)
                Spacer()
                if !r.isDone { ProgressView().controlSize(.mini) } else {
                    Text(r.error != nil ? "Échec" : r.code.map { "Code \($0)" } ?? "Sans code").foregroundStyle(r.code == 0 ? chrome.green : chrome.red)
                }
            }
            if let question = store.session(r.host.id).question, !r.isDone { QuestionCard(question: question) }
            let text = r.error ?? r.output
            if !text.isEmpty {
                ScrollView { Text(text).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 220).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(r.error != nil ? chrome.red : chrome.text)
            }
        }
        .padding(12)
        .background(chrome.sidebar, in: .rect(cornerRadius: 8))
    }

    private func run() {
        let hosts = store.hosts.filter { targets.contains($0.id) }
        let command = draft.command
        results = hosts.map { Result(id: $0.id, host: $0) }
        isRunning = true
        Task {
            await withTaskGroup(of: Void.self) { group in
                for host in hosts { group.addTask { await run(command, on: host) } }
            }
            isRunning = false
        }
    }

    private func run(_ command: String, on host: Host) async {
        var result = Result(id: host.id, host: host)
        do {
            let output = try await store.session(host.id).connect().exec(command: command, timeoutSecs: 120)
            result.output = [output.stdout, output.stderr].filter { !$0.isEmpty }.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if output.truncated { result.output += "\n— sortie coupée à 4 Mo —" }
            result.code = output.exitCode
        } catch { result.error = error.text }
        result.isDone = true
        if let index = results.firstIndex(where: { $0.id == host.id }) { results[index] = result }
    }
}

// MARK: Clés

struct KeysView: View {
    let store: Store
    @State private var keys: [KeyInfo] = []
    @State private var isCreating = false
    @State private var message: String?
    @Environment(\.chrome) private var chrome

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Clés SSH", subtitle: "Paires de clés trouvées dans ~/.ssh.") { Button("Nouvelle clé") { isCreating = true } }
            if let message { Text(message).foregroundStyle(chrome.dim).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 24).padding(.bottom, 10) }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(keys, id: \.path) { key in
                        HStack(spacing: 12) {
                            Image(systemName: "key").foregroundStyle(chrome.dim).frame(width: 26)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(key.name)
                                Text("\(key.algorithm)  \(key.fingerprint)").font(.system(size: 11, design: .monospaced)).foregroundStyle(chrome.dim).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Button("Copier la clé publique") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(key.publicKey, forType: .string)
                                message = "Clé publique de \(key.name) copiée."
                            }
                            Menu("Installer sur") { ForEach(store.hosts) { host in Button(host.name) { install(key, on: host) } } }.fixedSize().disabled(store.hosts.isEmpty)
                        }
                        .padding(.vertical, 11)
                        Rectangle().fill(chrome.line).frame(height: 1)
                    }
                }
                .padding(.horizontal, 24)
            }
            .overlay { if keys.isEmpty { Text("Aucune clé dans ~/.ssh.").foregroundStyle(chrome.dim) } }
        }
        .overlay { ForEach(store.activeSessions.filter { $0.question != nil }.prefix(1), id: \.hostID) { QuestionCard(question: $0.question!) } }
        .onAppear { keys = listKeys() }
        .sheet(isPresented: $isCreating) { NewKeyView { keys = listKeys(); message = "Clé \($0.name) créée." } }
    }

    private func install(_ key: KeyInfo, on host: Host) {
        message = "Installation sur \(host.name)…"
        Task {
            do {
                let added = try await store.session(host.id).connect().installPublicKey(publicKey: key.publicKey)
                if var host = store.host(host.id), !host.keyPaths.contains(key.path) {
                    host.keyPaths.append(key.path)
                    store.save(host)
                }
                message = added ? "\(host.name) accepte maintenant la clé \(key.name)." : "\(host.name) avait déjà la clé \(key.name)."
            } catch { message = "\(host.name) : \(error.text)" }
        }
    }
}

private struct NewKeyView: View {
    let created: (KeyInfo) -> Void
    @State private var name = "id_ed25519"
    @State private var comment = "\(NSUserName())@\(ProcessInfo.processInfo.hostName)"
    @State private var passphrase = ""
    @State private var again = ""
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    private var isValid: Bool { !name.isEmpty && !name.contains("/") && !name.hasPrefix(".") && passphrase == again }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Fichier dans ~/.ssh", text: $name)
                    TextField("Commentaire", text: $comment)
                    SecureField("Phrase secrète", text: $passphrase, prompt: Text("Recommandée"))
                    SecureField("Confirmation", text: $again)
                } footer: { Text(error ?? (passphrase != again ? "Les deux phrases diffèrent." : "Clé Ed25519. La phrase secrète protège la clé si quelqu'un copie le fichier.")).foregroundStyle(error != nil ? .red : .secondary) }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Annuler") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Créer") {
                    do {
                        created(try generateKey(path: "~/.ssh/\(name)", comment: comment, passphrase: passphrase.isEmpty ? nil : passphrase))
                        dismiss()
                    } catch { self.error = error.text }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!isValid)
            }
            .padding(14)
        }
        .frame(width: 420, height: 290)
    }
}
