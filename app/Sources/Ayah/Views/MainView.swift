import SwiftUI

struct MainView: View {
    @Bindable var workspace: Workspace
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("sidebarWidth") private var sidebarWidth = 236.0

    var body: some View {
        let chrome = Chrome(Preferences.shared.theme(dark: colorScheme == .dark))
        HStack(spacing: 0) {
            if workspace.isSidebarShown {
                Sidebar(workspace: workspace)
                    .frame(width: sidebarWidth)
                    .background(chrome.sidebar)
                Rectangle().fill(chrome.line).frame(width: 1)
                    .overlay { ResizeHandle(value: $sidebarWidth, range: 190...400) }
                    .zIndex(1)
            }
            VStack(spacing: 0) {
                TabBar(workspace: workspace)
                Rectangle().fill(chrome.line).frame(height: 1)
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(chrome.background)
        .foregroundStyle(chrome.text)
        .tint(chrome.accent)
        .overlay { if workspace.isPaletteShown { Palette(workspace: workspace) } }
        .environment(\.chrome, chrome)
        .ignoresSafeArea()
        .frame(minWidth: 760, minHeight: 460)
        .sheet(item: $workspace.editedHost) { HostEditor(host: $0, store: workspace.store).environment(\.chrome, chrome) }
        .sheet(isPresented: $workspace.isImporting) { ImportView(store: workspace.store).environment(\.chrome, chrome) }
        .alert("Enregistrement impossible", isPresented: Binding(
            get: { workspace.store.saveError != nil }, set: { if !$0 { workspace.store.saveError = nil } }
        )) {} message: { Text(workspace.store.saveError ?? "") }
    }

    private var chromeLine: Color { Chrome(Preferences.shared.theme(dark: colorScheme == .dark)).line }

    @ViewBuilder private var content: some View {
        if let tab = workspace.current {
            switch tab.content {
            case .terminals(let node):
                HStack(spacing: 0) {
                    SplitView(node: node, tab: tab, workspace: workspace).id(tab.id)
                    if workspace.isAssistantShown, let pane = tab.focused {
                        Rectangle().fill(chromeLine).frame(width: 1)
                        AssistantPanel(pane: pane) { workspace.isAssistantShown = false }.id(pane.id).frame(width: 340)
                    }
                }
            case .files(let model): FilesView(model: model).id(tab.id)
            case .monitor(let model): MonitorView(model: model, workspace: workspace).id(tab.id)
            case .tunnels: TunnelsView(store: workspace.store)
            case .snippets: SnippetsView(workspace: workspace)
            case .keys: KeysView(store: workspace.store)
            case .recordings: RecordingsView()
            }
        } else {
            Welcome(workspace: workspace)
        }
    }
}

struct ResizeHandle: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    @State private var start: Double?

    var body: some View {
        Color.clear.frame(width: 9).contentShape(.rect)
            .onHover { $0 ? NSCursor.resizeLeftRight.push() : NSCursor.pop() }
            .gesture(DragGesture(coordinateSpace: .global)
                .onChanged {
                    let from = start ?? value
                    start = from
                    value = min(max(from + $0.translation.width, range.lowerBound), range.upperBound)
                }
                .onEnded { _ in start = nil })
    }
}

struct Welcome: View {
    let workspace: Workspace
    @Environment(\.chrome) private var chrome

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 6) {
                Text(workspace.store.hosts.isEmpty ? "Ajoutez votre premier serveur" : "Aucun onglet ouvert")
                    .font(.title2.weight(.semibold))
                Text(workspace.store.hosts.isEmpty
                    ? "Ayah lit votre fichier ~/.ssh/config et reprend vos hôtes, clés et tunnels."
                    : "Double-cliquez sur un hôte, ou tapez son nom avec ⌘K.")
                    .foregroundStyle(chrome.dim)
            }
            HStack {
                if workspace.store.hosts.isEmpty {
                    Button("Importer ~/.ssh/config") { workspace.isImporting = true }.buttonStyle(.borderedProminent)
                    Button("Ajouter un hôte") { workspace.editedHost = Host() }
                } else {
                    Button("Ouvrir un hôte") { workspace.isPaletteShown = true }.buttonStyle(.borderedProminent)
                }
            }
            .controlSize(.large)
            if !workspace.store.hosts.isEmpty { recents }
        }
        .frame(width: 420, alignment: .leading)
    }

    private var recents: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(workspace.store.hosts.filter { $0.lastUsed != nil }.sorted { $0.lastUsed! > $1.lastUsed! }.prefix(5)) { host in
                Button { workspace.openTerminal(host) } label: {
                    HStack(spacing: 10) {
                        HostBadge(host: host)
                        Text(host.name)
                        Spacer()
                        Text(host.lastUsed!, format: .relative(presentation: .named)).foregroundStyle(chrome.dim)
                    }
                    .padding(.vertical, 5).contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
    }
}
