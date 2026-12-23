import SwiftUI

/// Arbre des panneaux d'un onglet.
indirect enum SplitNode {
    case leaf(TerminalPane)
    case split(id: UUID, axis: Axis, first: SplitNode, second: SplitNode)

    var panes: [TerminalPane] {
        switch self {
        case .leaf(let pane): [pane]
        case .split(_, _, let a, let b): a.panes + b.panes
        }
    }

    func splitting(_ target: TerminalPane, axis: Axis, with new: TerminalPane) -> SplitNode {
        switch self {
        case .leaf(let pane):
            pane === target ? .split(id: UUID(), axis: axis, first: self, second: .leaf(new)) : self
        case .split(let id, let a, let first, let second):
            .split(id: id, axis: a, first: first.splitting(target, axis: axis, with: new), second: second.splitting(target, axis: axis, with: new))
        }
    }

    /// nil quand il ne reste aucun panneau.
    func removing(_ target: TerminalPane) -> SplitNode? {
        switch self {
        case .leaf(let pane): return pane === target ? nil : self
        case .split(let id, let axis, let first, let second):
            guard let a = first.removing(target) else { return second }
            guard let b = second.removing(target) else { return first }
            return .split(id: id, axis: axis, first: a, second: b)
        }
    }
}

@MainActor @Observable
final class Tab: Identifiable {
    enum Content {
        case terminals(SplitNode)
        case files(FilesModel)
        case monitor(MonitorModel)
        case tunnels, snippets, keys, recordings
    }

    let id = UUID()
    var content: Content
    var focused: TerminalPane?

    init(_ content: Content) {
        self.content = content
        if case .terminals(let node) = content { focused = node.panes.first }
    }

    var panes: [TerminalPane] { if case .terminals(let node) = content { node.panes } else { [] } }

    var hostID: UUID? {
        switch content {
        case .terminals: focused?.hostID
        case .files(let model): model.hostID
        case .monitor(let model): model.hostID
        default: nil
        }
    }
}

@MainActor @Observable
final class Workspace {
    let store: Store
    private(set) var tabs: [Tab] = []
    var selectedID: UUID? { didSet { focusCurrent() } }
    var isPaletteShown = false
    var isSidebarShown = true
    var isAssistantShown = false { didSet { if !isAssistantShown { focusCurrent() } } }
    var editedHost: Host?
    var isImporting = false

    init(store: Store) { self.store = store }

    var current: Tab? { tabs.first { $0.id == selectedID } }
    var currentPane: TerminalPane? { current?.focused }

    // MARK: Onglets

    /// Reprend d'abord une session laissée ouverte sur ce serveur.
    func openTerminal(_ host: Host, shell: String? = nil) {
        let open = Set(tabs.flatMap(\.panes).compactMap(\.shellName))
        let name = shell ?? store.shells.first { $0.hostID == host.id && !open.contains($0.name) }?.name
        add(Tab(.terminals(.leaf(makePane(host, shell: name)))))
    }

    /// Ferme l'onglet sans arrêter ses programmes.
    func detachCurrent() {
        guard let pane = currentPane else { return }
        close(pane, keepingShell: true)
    }

    func openFiles(_ host: Host) {
        add(Tab(.files(FilesModel(host: host, session: store.session(host.id)))))
    }

    func openMonitor(_ host: Host) {
        let existing = tabs.first { if case .monitor(let model) = $0.content { model.hostID == host.id } else { false } }
        if let existing { selectedID = existing.id; return }
        add(Tab(.monitor(MonitorModel(host: host, session: store.session(host.id)))))
    }

    /// Connexion directe à une adresse tapée. L'hôte est enregistré.
    func quickConnect(_ host: Host) {
        let known = store.hosts.first { $0.endpoint == host.endpoint }
        if known == nil { store.save(host) }
        openTerminal(known ?? host)
    }

    enum Tool { case tunnels, snippets, keys, recordings }

    func open(_ tool: Tool) {
        let existing = tabs.first { tab in
            switch (tab.content, tool) {
            case (.tunnels, .tunnels), (.snippets, .snippets), (.keys, .keys), (.recordings, .recordings): true
            default: false
            }
        }
        if let existing { selectedID = existing.id; return }
        let content: Tab.Content = switch tool {
        case .tunnels: .tunnels
        case .snippets: .snippets
        case .keys: .keys
        case .recordings: .recordings
        }
        add(Tab(content))
    }

    private func add(_ tab: Tab) {
        let index = tabs.firstIndex { $0.id == selectedID }.map { $0 + 1 } ?? tabs.count
        tabs.insert(tab, at: index)
        selectedID = tab.id
    }

    func close(_ tab: Tab) {
        for pane in tab.panes { pane.close() }
        if case .files(let model) = tab.content { model.close() }
        if case .monitor(let model) = tab.content { model.stop() }
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        tabs.remove(at: index)
        if selectedID == tab.id { selectedID = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id }
        releaseSessions()
    }

    /// Ferme les connexions que plus rien n'utilise. Un tunnel actif ou un fichier en cours d'édition garde la sienne.
    private func releaseSessions() {
        let used = Set(tabs.flatMap { tab in tab.panes.map(\.hostID) + [tab.hostID].compactMap { $0 } })
        for session in store.activeSessions where !used.contains(session.hostID) && session.forwards.isEmpty && session.edits.items.isEmpty {
            session.disconnect()
        }
    }

    func select(offset: Int) {
        guard let index = tabs.firstIndex(where: { $0.id == selectedID }) else { return }
        selectedID = tabs[(index + offset + tabs.count) % tabs.count].id
    }

    func select(index: Int) {
        if index == 8 { selectedID = tabs.last?.id ?? selectedID } else if tabs.indices.contains(index) { selectedID = tabs[index].id }
    }

    func move(_ id: UUID, before target: UUID) {
        guard id != target, let from = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs.remove(at: from)
        tabs.insert(tab, at: tabs.firstIndex { $0.id == target } ?? tabs.count)
    }

    private func focusCurrent() { current?.focused?.focus() }

    func toggleRecording() {
        guard let pane = currentPane else { return }
        if pane.isRecording { pane.stopRecording() } else { pane.startRecording(title: store.host(pane.hostID)?.name ?? "Terminal") }
    }

    // MARK: Panneaux

    private func makePane(_ host: Host, shell: String? = nil) -> TerminalPane {
        let pane = TerminalPane(host: host, session: store.session(host.id), shellName: shell)
        pane.onClose = { [weak self, weak pane] in if let pane { self?.close(pane) } }
        pane.onFocus = { [weak self, weak pane] in
            guard let pane, let tab = self?.tabs.first(where: { $0.panes.contains { $0 === pane } }) else { return }
            if tab.focused !== pane { tab.focused = pane }
        }
        return pane
    }

    func split(_ axis: Axis) {
        guard let tab = current, let pane = tab.focused, let host = store.host(pane.hostID),
              case .terminals(let node) = tab.content else { return }
        let new = makePane(host)
        tab.content = .terminals(node.splitting(pane, axis: axis, with: new))
        tab.focused = new
        new.focus()
    }

    func close(_ pane: TerminalPane, keepingShell: Bool = false) {
        guard let tab = tabs.first(where: { $0.panes.contains { $0 === pane } }), case .terminals(let node) = tab.content else { return }
        pane.close(keepingShell: keepingShell)
        guard let rest = node.removing(pane) else { return close(tab) }
        tab.content = .terminals(rest)
        if tab.focused === pane { tab.focused = rest.panes.first }
        if tab.id == selectedID { focusCurrent() }
        releaseSessions()
    }

    func closeCurrent() {
        if let pane = currentPane { close(pane) } else if let tab = current { close(tab) }
    }

    func focusPane(offset: Int) {
        guard let tab = current, let index = tab.panes.firstIndex(where: { $0 === tab.focused }) else { return }
        let panes = tab.panes
        tab.focused = panes[(index + offset + panes.count) % panes.count]
        tab.focused?.focus()
    }
}
