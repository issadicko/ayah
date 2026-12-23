import SwiftUI

struct Sidebar: View {
    @Bindable var workspace: Workspace
    @State private var query = ""
    @State private var selection: UUID?
    @State private var deleting: Host?
    @AppStorage("collapsedGroups") private var collapsed = ""
    @Environment(\.chrome) private var chrome

    private var store: Store { workspace.store }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                WindowDragArea()
                IconButton(symbol: "square.and.arrow.down", help: "Importer ~/.ssh/config") { workspace.isImporting = true }
                IconButton(symbol: "plus", help: "Nouvel hôte (⌘N)") { workspace.editedHost = Host() }
            }
            .frame(height: 40).padding(.trailing, 8)
            search
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    section("", hosts: filtered("")) 
                    ForEach(store.groups, id: \.self) { group in
                        let hosts = filtered(group)
                        if !hosts.isEmpty { section(group, hosts: hosts) }
                    }
                }
                .padding(.horizontal, 8).padding(.bottom, 8)
            }
            .overlay { if !query.isEmpty && store.hosts.allSatisfy({ !$0.matches(query) }) { noMatch } }
            Rectangle().fill(chrome.line).frame(height: 1)
            HStack(spacing: 4) {
                IconButton(symbol: "arrow.left.arrow.right", help: "Tunnels", size: 28) { workspace.open(.tunnels) }
                IconButton(symbol: "text.append", help: "Snippets", size: 28) { workspace.open(.snippets) }
                IconButton(symbol: "key", help: "Clés SSH", size: 28) { workspace.open(.keys) }
                IconButton(symbol: "record.circle", help: "Enregistrements", size: 28) { workspace.open(.recordings) }
                Spacer()
                SettingsLink { Image(systemName: "gearshape").font(.system(size: 12, weight: .medium)).frame(width: 28, height: 28).contentShape(.rect) }
                    .buttonStyle(.plain).foregroundStyle(chrome.dim).help("Réglages (⌘,)")
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
        }
        .confirmationDialog("Supprimer \(deleting?.name ?? "") ?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Supprimer", role: .destructive) {
                if let host = deleting {
                    for tab in workspace.tabs where tab.hostID == host.id { workspace.close(tab) }
                    store.delete(host)
                }
            }
        } message: { Text("L'hôte, ses tunnels et son mot de passe enregistré disparaissent de ce Mac. Le serveur ne change pas.") }
    }

    private func filtered(_ group: String) -> [Host] {
        store.hosts.filter { $0.group == group && (query.isEmpty || $0.matches(query)) }
    }

    private var search: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(chrome.dim)
            TextField("Filtrer ou user@hôte", text: $query)
                .textFieldStyle(.plain)
                .onSubmit(submit)
                .onExitCommand { query = "" }
        }
        .padding(.horizontal, 8).frame(height: 28)
        .background(chrome.raised, in: .rect(cornerRadius: 7))
        .padding(.horizontal, 10).padding(.bottom, 8)
    }

    private func submit() {
        if let host = store.hosts.first(where: { $0.matches(query) }) {
            workspace.openTerminal(host)
        } else if let host = Host.parse(query) {
            workspace.quickConnect(host)
        } else { return }
        query = ""
    }

    private var noMatch: some View {
        VStack(spacing: 6) {
            Text("Aucun hôte ne correspond")
            if let host = Host.parse(query) { Text("Entrée pour se connecter à \(host.endpoint)").font(.caption) }
        }
        .foregroundStyle(chrome.dim).multilineTextAlignment(.center).padding()
    }

    @ViewBuilder private func section(_ group: String, hosts: [Host]) -> some View {
        let isCollapsed = query.isEmpty && !group.isEmpty && collapsed.split(separator: "\n").contains(Substring(group))
        if !group.isEmpty {
            Button {
                var names = collapsed.split(separator: "\n").map(String.init)
                if isCollapsed { names.removeAll { $0 == group } } else { names.append(group) }
                collapsed = names.joined(separator: "\n")
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    Text(group).font(.system(size: 11, weight: .semibold))
                    Spacer()
                    if isCollapsed { Text("\(hosts.count)").font(.system(size: 11)) }
                }
                .foregroundStyle(chrome.dim)
                .padding(.horizontal, 6).padding(.top, 12).padding(.bottom, 4).contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
        if !isCollapsed {
            ForEach(hosts) { host in
                HostRow(host: host, session: store.session(host.id), isSelected: selection == host.id)
                    .onTapGesture(count: 2) { workspace.openTerminal(host) }
                    .simultaneousGesture(TapGesture().onEnded { selection = host.id })
                    .contextMenu { menu(host) }
                    .accessibilityAction { workspace.openTerminal(host) }
            }
        }
    }

    @ViewBuilder private func menu(_ host: Host) -> some View {
        Button("Ouvrir un terminal") { workspace.openTerminal(host) }
        Button("Ouvrir les fichiers") { workspace.openFiles(host) }
        Button("Ouvrir le tableau de bord") { workspace.openMonitor(host) }
        Divider()
        Button("Modifier…") { workspace.editedHost = host }
        Button("Dupliquer") {
            var copy = host
            copy.id = UUID()
            copy.label = host.name + " (copie)"
            (copy.sshAlias, copy.lastUsed) = (nil, nil)
            copy.tunnels = host.tunnels.map { var t = $0; t.id = UUID(); return t }
            workspace.editedHost = copy
        }
        Button("Copier la commande ssh") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("ssh \(host.user)@\(host.address)" + (host.port == 22 ? "" : " -p \(host.port)"), forType: .string)
        }
        Divider()
        if store.session(host.id).isConnected { Button("Déconnecter") { store.session(host.id).disconnect() } }
        Button("Supprimer…", role: .destructive) { deleting = host }
    }
}

private struct HostRow: View {
    let host: Host
    let session: HostSession
    let isSelected: Bool
    @Environment(\.chrome) private var chrome
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 9) {
            HostBadge(host: host)
            VStack(alignment: .leading, spacing: 1) {
                Text(host.name).lineLimit(1)
                Text(host.endpoint).font(.system(size: 10.5)).foregroundStyle(chrome.dim).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            ForEach(host.tags.prefix(2), id: \.self) { tag in
                Text(tag).font(.system(size: 10)).lineLimit(1)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .foregroundStyle(chrome.dim)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(chrome.line))
            }
            StatusDot(session: session)
        }
        .padding(.horizontal, 6).padding(.vertical, 5)
        .background(isSelected ? chrome.selection : hovering ? chrome.hover : .clear, in: .rect(cornerRadius: 7))
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

struct StatusDot: View {
    let session: HostSession
    @Environment(\.chrome) private var chrome

    var body: some View {
        switch session.state {
        case .idle: EmptyView()
        case .connected: dot(chrome.green, "Connecté")
        case .connecting, .waiting: dot(chrome.yellow, "Connexion en cours")
        case .failed: dot(chrome.red, "Connexion échouée")
        }
    }

    private func dot(_ color: Color, _ label: String) -> some View {
        Circle().fill(color).frame(width: 7, height: 7).help(label).accessibilityLabel(label)
    }
}
