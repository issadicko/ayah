import SwiftUI

struct TabBar: View {
    @Bindable var workspace: Workspace
    @Environment(\.chrome) private var chrome

    var body: some View {
        HStack(spacing: 4) {
            if !workspace.isSidebarShown { WindowDragArea().frame(width: 74) }
            IconButton(symbol: "sidebar.left", help: "Afficher ou masquer les hôtes (⌘⌥S)") { workspace.isSidebarShown.toggle() }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(workspace.tabs) { tab in
                        TabItem(tab: tab, workspace: workspace)
                            .draggable(tab.id.uuidString)
                            .dropDestination(for: String.self) { ids, _ in
                                guard let id = ids.first.flatMap(UUID.init) else { return false }
                                workspace.move(id, before: tab.id)
                                return true
                            }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: tabsWidth)
            IconButton(symbol: "plus", help: "Nouvel onglet (⌘T)") { workspace.isPaletteShown = true }
            WindowDragArea()
            if let pane = workspace.currentPane {
                if pane.shellName != nil, let reason = pane.session.missingPersistence {
                    Image(systemName: "bolt.slash").font(.system(size: 11)).foregroundStyle(chrome.dim).padding(.trailing, 4)
                        .help("Une coupure arrêtera les programmes : \(reason).").accessibilityLabel("Session non gardée : \(reason)")
                }
                Latency(session: pane.session)
                RecordButton(pane: pane) { workspace.toggleRecording() }
                IconButton(symbol: "sparkles", help: "Assistant (⌘J)") { workspace.isAssistantShown.toggle() }
                IconButton(symbol: "folder", help: "Fichiers du serveur (⌘⇧F)") {
                    if let host = workspace.store.host(pane.hostID) { workspace.openFiles(host) }
                }
                IconButton(symbol: "gauge.with.dots.needle.33percent", help: "Tableau de bord du serveur (⌘I)") {
                    if let host = workspace.store.host(pane.hostID) { workspace.openMonitor(host) }
                }
                IconButton(symbol: "rectangle.split.2x1", help: "Diviser à droite (⌘D)") { workspace.split(.horizontal) }
                IconButton(symbol: "rectangle.split.1x2", help: "Diviser en bas (⌘⇧D)") { workspace.split(.vertical) }
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 40)
    }

    private var tabsWidth: CGFloat { CGFloat(workspace.tabs.count) * 174 }
}

private struct RecordButton: View {
    let pane: TerminalPane
    let action: () -> Void
    @Environment(\.chrome) private var chrome

    var body: some View {
        if pane.isRecording {
            Button(action: action) {
                HStack(spacing: 5) {
                    Circle().fill(chrome.red).frame(width: 7, height: 7)
                    Text("Enregistrement").font(.system(size: 11))
                }
                .padding(.horizontal, 7).frame(height: 22)
                .background(chrome.red.opacity(0.15), in: .rect(cornerRadius: 6))
            }
            .buttonStyle(.plain).fixedSize().help("Arrêter l'enregistrement (⌘⇧R)")
        } else {
            IconButton(symbol: pane.recordingError == nil ? "record.circle" : "exclamationmark.circle", help: pane.recordingError ?? "Enregistrer la session (⌘⇧R)", action: action)
        }
    }
}

private struct Latency: View {
    let session: HostSession
    @Environment(\.chrome) private var chrome

    var body: some View {
        if let ms = session.latency {
            Text(ms < 10 ? "\(ms, format: .number.precision(.fractionLength(1))) ms" : "\(ms, format: .number.precision(.fractionLength(0))) ms")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(ms < 100 ? chrome.dim : ms < 250 ? chrome.yellow : chrome.red)
                .fixedSize().padding(.trailing, 4)
                .help("Aller-retour SSH avec le serveur, mesuré toutes les 5 s")
        }
    }
}

private struct TabItem: View {
    let tab: Tab
    let workspace: Workspace
    @Environment(\.chrome) private var chrome
    @State private var hovering = false

    private var isSelected: Bool { workspace.selectedID == tab.id }
    private var host: Host? { tab.hostID.flatMap(workspace.store.host) }

    private var title: String {
        switch tab.content {
        case .terminals: host?.name ?? "Terminal"
        case .files: host?.name ?? "Fichiers"
        case .monitor: host?.name ?? "Tableau de bord"
        case .tunnels: "Tunnels"
        case .snippets: "Snippets"
        case .keys: "Clés SSH"
        case .recordings: "Enregistrements"
        }
    }

    private var symbol: String {
        switch tab.content {
        case .terminals: "terminal"
        case .files: "folder"
        case .monitor: "gauge.with.dots.needle.33percent"
        case .tunnels: "arrow.left.arrow.right"
        case .snippets: "text.append"
        case .keys: "key"
        case .recordings: "record.circle"
        }
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(host.map { chrome.tint($0.name) } ?? chrome.dim)
            Text(title).lineLimit(1)
            if tab.panes.count > 1 { Text("\(tab.panes.count)").font(.system(size: 10)).foregroundStyle(chrome.dim) }
            Spacer(minLength: 0)
            if hovering || isSelected {
                Button { workspace.close(tab) } label: {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).frame(width: 16, height: 16).contentShape(.rect)
                }
                .buttonStyle(.plain).foregroundStyle(chrome.dim).accessibilityLabel("Fermer l'onglet")
            } else if let host {
                StatusDot(session: workspace.store.session(host.id)).frame(width: 16)
            }
        }
        .font(.system(size: 12))
        .padding(.leading, 10).padding(.trailing, 6)
        .frame(width: 170, height: 28)
        .background(isSelected ? chrome.raised : hovering ? chrome.hover : .clear, in: .rect(cornerRadius: 7))
        .foregroundStyle(isSelected ? chrome.text : chrome.dim)
        .contentShape(.rect)
        .onTapGesture { workspace.selectedID = tab.id }
        .onHover { hovering = $0 }
        .help(tab.focused?.title ?? "")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Onglet \(title)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { workspace.selectedID = tab.id }
    }
}
