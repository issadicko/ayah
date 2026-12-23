import SwiftUI

/// ⌘K : hôtes, onglets, snippets et actions dans une seule liste.
struct Palette: View {
    @Bindable var workspace: Workspace
    @State private var query = ""
    @State private var index = 0
    @FocusState private var focused: Bool
    @Environment(\.chrome) private var chrome

    private struct Item: Identifiable {
        let id: String
        let symbol: String
        let title: String
        var detail = ""
        var kind = ""
        var host: Host?
        /// Action de Entrée, puis de ⌥Entrée.
        let run: () -> Void
        var alternate: (() -> Void)?
    }

    private var items: [Item] {
        var items: [Item] = []
        let hosts = workspace.store.hosts.filter { query.isEmpty || $0.matches(query) }
            .sorted { rank($0) > rank($1) }
        items += hosts.map { host in
            Item(id: host.id.uuidString, symbol: "terminal", title: host.name, detail: host.endpoint, kind: "Hôte", host: host,
                 run: { workspace.openTerminal(host) }, alternate: { workspace.openFiles(host) })
        }
        if !query.isEmpty {
            if workspace.currentPane != nil {
                items += workspace.store.snippets.filter { matches($0.name + " " + $0.command) }.map { snippet in
                    Item(id: snippet.id.uuidString, symbol: "text.append", title: snippet.name, detail: snippet.command, kind: "Snippet",
                         run: { workspace.currentPane?.insert(snippet.command, run: false) },
                         alternate: { workspace.currentPane?.insert(snippet.command, run: true) })
                }
            }
            items += actions.filter { matches($0.title) }
            if let host = Host.parse(query), !workspace.store.hosts.contains(where: { $0.endpoint == host.endpoint || $0.name == query }) {
                items.append(Item(id: "quick", symbol: "bolt", title: "Se connecter à \(host.endpoint)", run: { workspace.quickConnect(host) }))
            }
        }
        return items
    }

    private var actions: [Item] {
        [
            Item(id: "new", symbol: "plus", title: "Nouvel hôte", kind: "Action", run: { workspace.editedHost = Host() }),
            Item(id: "import", symbol: "square.and.arrow.down", title: "Importer ~/.ssh/config", kind: "Action", run: { workspace.isImporting = true }),
            Item(id: "tunnels", symbol: "arrow.left.arrow.right", title: "Tunnels", kind: "Action", run: { workspace.open(.tunnels) }),
            Item(id: "snippets", symbol: "text.append", title: "Snippets", kind: "Action", run: { workspace.open(.snippets) }),
            Item(id: "recordings", symbol: "record.circle", title: "Enregistrements", kind: "Action", run: { workspace.open(.recordings) }),
            Item(id: "assistant", symbol: "sparkles", title: "Assistant", kind: "Action", run: { workspace.isAssistantShown = true }),
            Item(id: "keys", symbol: "key", title: "Clés SSH", kind: "Action", run: { workspace.open(.keys) }),
        ]
    }

    private func matches(_ text: String) -> Bool {
        query.split(separator: " ").allSatisfy { text.localizedStandardContains($0) }
    }

    /// Le nom qui commence par la recherche passe devant, puis le plus récent.
    private func rank(_ host: Host) -> Double {
        let starts = !query.isEmpty && host.name.lowercased().hasPrefix(query.lowercased())
        return (starts ? 1e12 : 0) + (host.lastUsed?.timeIntervalSince1970 ?? 0)
    }

    var body: some View {
        let items = items
        ZStack(alignment: .top) {
            Color.black.opacity(0.18).contentShape(.rect).onTapGesture(perform: close)
            VStack(spacing: 0) {
                TextField("Hôte, snippet, action ou user@hôte", text: $query)
                    .textFieldStyle(.plain).font(.system(size: 16)).focused($focused)
                    .padding(.horizontal, 16).frame(height: 48)
                    .onChange(of: query) { index = 0 }
                    .onKeyPress(.downArrow) { index = min(index + 1, max(items.count - 1, 0)); return .handled }
                    .onKeyPress(.upArrow) { index = max(index - 1, 0); return .handled }
                    .onKeyPress(keys: [.return]) { press in
                        guard items.indices.contains(index) else { return .handled }
                        run(items[index], alternate: press.modifiers.contains(.option))
                        return .handled
                    }
                    .onExitCommand(perform: close)
                Rectangle().fill(chrome.line).frame(height: 1)
                if items.isEmpty {
                    Text("Aucun résultat").foregroundStyle(chrome.dim).padding(24)
                } else {
                    list(items)
                    footer(items.indices.contains(index) ? items[index] : nil)
                }
            }
            .frame(width: 560)
            .background(chrome.sidebar, in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(chrome.line))
            .shadow(color: .black.opacity(0.35), radius: 30, y: 12)
            .padding(.top, 90)
        }
        .onAppear { focused = true }
    }

    private func list(_ items: [Item]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { offset, item in
                        HStack(spacing: 10) {
                            if let host = item.host { HostBadge(host: host, size: 24) } else {
                                Image(systemName: item.symbol).frame(width: 24, height: 24).foregroundStyle(chrome.dim)
                            }
                            Text(item.title).lineLimit(1)
                            Text(item.detail).foregroundStyle(chrome.dim).lineLimit(1).truncationMode(.tail)
                            Spacer()
                            Text(item.kind).font(.system(size: 11)).foregroundStyle(chrome.dim)
                        }
                        .padding(.horizontal, 10).frame(height: 36)
                        .background(offset == index ? chrome.selection : .clear, in: .rect(cornerRadius: 7))
                        .contentShape(.rect)
                        .onTapGesture { run(item, alternate: NSEvent.modifierFlags.contains(.option)) }
                        .id(item.id)
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 340)
            .fixedSize(horizontal: false, vertical: true)
            .onChange(of: index) { if items.indices.contains(index) { proxy.scrollTo(items[index].id) } }
        }
    }

    @ViewBuilder private func footer(_ item: Item?) -> some View {
        if item?.alternate != nil {
            Rectangle().fill(chrome.line).frame(height: 1)
            Text(item?.host != nil ? "Entrée : terminal     ⌥Entrée : fichiers" : "Entrée : insérer     ⌥Entrée : insérer et lancer")
                .font(.system(size: 11)).foregroundStyle(chrome.dim)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).frame(height: 30)
        }
    }

    private func run(_ item: Item, alternate: Bool) {
        close()
        if alternate, let action = item.alternate { action() } else { item.run() }
    }

    private func close() {
        workspace.isPaletteShown = false
        workspace.currentPane?.focus()
    }
}
