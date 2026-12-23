import Network
import SwiftUI

@main
struct AyahApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var workspace: Workspace
    @State private var sync: SyncEngine

    init() {
        let store = Store()
        _workspace = State(initialValue: Workspace(store: store))
        _sync = State(initialValue: SyncEngine(store: store))
    }

    var body: some Scene {
        Window("Ayah", id: "main") {
            MainView(workspace: workspace).onAppear {
                guard delegate.workspace == nil else { return }
                delegate.workspace = workspace
                sync.resume()
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 740)
        .commands { Commands(workspace: workspace) }
        Settings { SettingsView(sync: sync) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var workspace: Workspace?
    private let network = NWPathMonitor()

    func applicationDidFinishLaunching(_: Notification) {
        Preferences.shared.applyAppearance()
        RemoteEdits.cleanTemporaryFolders()
        NSWindow.allowsAutomaticWindowTabbing = false
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkSessions() }
        }
        network.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.checkSessions() }
        }
        network.start(queue: .main)
    }

    private func checkSessions() {
        for session in workspace?.store.activeSessions ?? [] { session.checkAfterWake() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        // Les sessions gardées par tmux reprendront : inutile d'alerter.
        let panes = workspace?.tabs.flatMap(\.panes) ?? []
        let tunnels = workspace?.store.activeSessions.contains { !$0.forwards.isEmpty } ?? false
        if !panes.isEmpty, !tunnels, panes.allSatisfy({ $0.isPersistent || !$0.session.isConnected }) { return .terminateNow }
        let count = workspace?.store.activeSessions.filter(\.isConnected).count ?? 0
        guard count > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = count == 1 ? "Quitter et couper la connexion ?" : "Quitter et couper \(count) connexions ?"
        alert.informativeText = "Les programmes des sessions non gardées s'arrêteront sur le serveur."
        alert.addButton(withTitle: "Quitter")
        alert.addButton(withTitle: "Annuler")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }
}

struct Commands: SwiftUI.Commands {
    @Bindable var workspace: Workspace

    var body: some SwiftUI.Commands {
        CommandGroup(replacing: .newItem) {
            Button("Nouvel onglet") { workspace.isPaletteShown = true }.keyboardShortcut("t")
            Button("Nouvel hôte…") { workspace.editedHost = Host() }.keyboardShortcut("n")
            Button("Importer ~/.ssh/config…") { workspace.isImporting = true }
            Divider()
            Button("Fermer") { if workspace.current != nil { workspace.closeCurrent() } else { NSApp.keyWindow?.performClose(nil) } }.keyboardShortcut("w")
            Button("Fermer sans arrêter les programmes") { workspace.detachCurrent() }.keyboardShortcut("w", modifiers: [.command, .shift])
                .disabled(workspace.currentPane?.isPersistent != true)
        }
        CommandGroup(replacing: .sidebar) {
            Button("Palette de commandes") { workspace.isPaletteShown.toggle() }.keyboardShortcut("k")
            Button(workspace.isSidebarShown ? "Masquer les hôtes" : "Afficher les hôtes") { workspace.isSidebarShown.toggle() }.keyboardShortcut("s", modifiers: [.command, .option])
            Divider()
        }
        CommandMenu("Terminal") {
            Group {
                Button("Diviser à droite") { workspace.split(.horizontal) }.keyboardShortcut("d")
                Button("Diviser en bas") { workspace.split(.vertical) }.keyboardShortcut("d", modifiers: [.command, .shift])
                Button("Panneau suivant") { workspace.focusPane(offset: 1) }.keyboardShortcut("]")
                Button("Panneau précédent") { workspace.focusPane(offset: -1) }.keyboardShortcut("[")
                Divider()
                Button("Rechercher…") { workspace.currentPane?.isSearching = true }.keyboardShortcut("f")
                Button("Effacer") { workspace.currentPane?.perform("clear_screen") }.keyboardShortcut("k", modifiers: [.command, .shift])
                Button("Fichiers du serveur") {
                    if let id = workspace.current?.hostID, let host = workspace.store.host(id) { workspace.openFiles(host) }
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                Button("Tableau de bord du serveur") {
                    if let id = workspace.current?.hostID, let host = workspace.store.host(id) { workspace.openMonitor(host) }
                }
                .keyboardShortcut("i")
                Divider()
                Button("Assistant") { workspace.isAssistantShown.toggle() }.keyboardShortcut("j")
                Button(workspace.currentPane?.isRecording == true ? "Arrêter l'enregistrement" : "Enregistrer la session") { workspace.toggleRecording() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
            .disabled(workspace.currentPane == nil)
        }
        CommandMenu("Onglets") {
            Button("Onglet suivant") { workspace.select(offset: 1) }.keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Onglet précédent") { workspace.select(offset: -1) }.keyboardShortcut("[", modifiers: [.command, .shift])
            Divider()
            ForEach(0..<9) { index in
                Button(index == 8 ? "Dernier onglet" : "Onglet \(index + 1)") { workspace.select(index: index) }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
            }
        }
    }
}
