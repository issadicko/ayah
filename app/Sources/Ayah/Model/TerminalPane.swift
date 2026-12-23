import AppKit
import AyahCore
import ayah_coreFFI
import GhosttyTerminal

/// Relie un terminal affiché à un shell distant. Utilisable depuis tout thread.
final class ShellPort: @unchecked Sendable {
    private let lock = NSLock()
    private var id: UInt64 = 0

    var shell: UInt64 {
        get { lock.withLock { id } }
        set { lock.withLock { id = newValue } }
    }

    func write(_ data: Data) {
        let id = shell
        guard id != 0 else { return }
        data.withUnsafeBytes { bytes in
            _ = ayah_shell_write(id, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
    }

    func resize(_ v: InMemoryTerminalViewport) {
        let id = shell
        if id != 0 { ayah_shell_resize(id, UInt32(v.columns), UInt32(v.rows), v.widthPixels, v.heightPixels) }
    }
}

/// Reçoit la sortie d'un shell. Vit jusqu'à `on_exit`.
private final class Sink {
    let output: InMemoryTerminalSession
    let onExit: @Sendable (Int32) -> Void
    init(output: InMemoryTerminalSession, onExit: @escaping @Sendable (Int32) -> Void) {
        (self.output, self.onExit) = (output, onExit)
    }
}

@MainActor @Observable
final class TerminalPane: NSObject, Identifiable {
    enum State: Equatable {
        case starting, running
        /// Le shell distant a rendu ce code.
        case ended(Int32)
        case failed(String)
    }

    let id = UUID()
    let hostID: UUID
    let session: HostSession
    private(set) var title = ""
    private(set) var state = State.starting
    private(set) var searchTotal: Int?
    private(set) var searchIndex: Int?
    var isSearching = false

    @ObservationIgnored let view = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    @ObservationIgnored let terminal: InMemoryTerminalSession
    @ObservationIgnored private let port = ShellPort()
    @ObservationIgnored private var surface: TerminalSurface?
    @ObservationIgnored private var viewport: InMemoryTerminalViewport?
    @ObservationIgnored private var sizeWaiters: [CheckedContinuation<Void, Never>] = []
    /// Augmente à chaque shell : les rappels d'un ancien shell sont ignorés.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var startedAt = Date.now
    @ObservationIgnored private let startupCommand: String?

    @ObservationIgnored var onClose: (() -> Void)?
    @ObservationIgnored var onFocus: (() -> Void)?

    init(host: Host, session: HostSession) {
        hostID = host.id
        self.session = session
        startupCommand = host.startupCommand.isEmpty ? nil : host.startupCommand
        let port = port
        let resized = Resized()
        terminal = InMemoryTerminalSession(
            write: { port.write($0) },
            resize: { viewport in
                port.resize(viewport)
                DispatchQueue.main.async { MainActor.assumeIsolated { resized.pane?.didResize(viewport) } }
            },
            suppressesPixelOnlyResizes: true
        )
        super.init()
        resized.pane = self
        // Au-delà de 4 Mo en attente, on cesse de lire : le serveur ralentit.
        terminal.setOutputBacklogHandler(highWater: 4 << 20, lowWater: 1 << 20) { backlogged in
            ayah_shell_pause(port.shell, backlogged)
        }
        view.delegate = self
        view.controller = Preferences.shared.controller
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(terminal))
        session.onReconnect(self) { [weak self] in self?.resume() }
        start()
    }

    private final class Resized: @unchecked Sendable { weak var pane: TerminalPane? }

    func start() {
        state = .starting
        generation += 1
        let generation = generation
        Task {
            do {
                let connection = try await session.connect()
                if viewport == nil { await withCheckedContinuation { sizeWaiters.append($0) } }
                guard generation == self.generation, let viewport else { return }
                let size = TermSize(
                    cols: UInt32(viewport.columns), rows: UInt32(viewport.rows),
                    widthPx: viewport.widthPixels, heightPx: viewport.heightPixels
                )
                let id = try await connection.openShell(size: size, startupCommand: startupCommand)
                guard generation == self.generation else { return ayah_shell_close(id) }
                attach(id, generation)
            } catch {
                if generation == self.generation { state = .failed(error.text) }
            }
        }
    }

    private func attach(_ id: UInt64, _ generation: Int) {
        let sink = Sink(output: terminal) { [weak self] code in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.shellEnded(code, generation) } }
        }
        let context = Unmanaged.passRetained(sink)
        let attached = ayah_shell_attach(id, context.toOpaque(), { context, bytes, count in
            guard let context, let bytes else { return }
            Unmanaged<Sink>.fromOpaque(context).takeUnretainedValue().output.receive(Data(bytes: bytes, count: count))
        }, { context, code in
            guard let context else { return }
            Unmanaged<Sink>.fromOpaque(context).takeRetainedValue().onExit(code)
        })
        guard attached else {
            context.release()
            state = .failed("Le shell s'est fermé avant l'affichage.")
            return
        }
        port.shell = id
        state = .running
        startedAt = .now
        // La fenêtre a pu changer de taille pendant l'ouverture du shell.
        if let viewport { port.resize(viewport) }
    }

    private func shellEnded(_ code: Int32, _ generation: Int) {
        guard generation == self.generation else { return }
        port.shell = 0
        if code < 0 {
            // Connexion coupée : la session reconnecte et `resume` rouvrira un shell.
            // Si elle tient encore après 1 s, seul ce shell est mort.
            state = .starting
            Task {
                try? await Task.sleep(for: .seconds(1))
                if generation == self.generation, state == .starting, session.isConnected { state = .ended(code) }
            }
            return
        }
        // Un shell qui finit aussitôt cache souvent une erreur : on la laisse lisible.
        if Date.now.timeIntervalSince(startedAt) > 2 { onClose?() } else { state = .ended(code) }
    }

    private func resume() {
        // Un shell terminé normalement reste fermé. Un shell tué (-1) revient :
        // le serveur a pu le tuer plusieurs secondes avant de couper.
        if case .ended(let code) = state, code >= 0 { return }
        if port.shell != 0 { ayah_shell_close(port.shell); port.shell = 0 }
        // Quitte l'écran alternatif et les modes souris laissés par vim, htop…
        terminal.receive("\u{1b}[?1049l\u{1b}[?1000;1002;1003;1006;2004;1l\u{1b}[?25h\u{1b}[<u\u{1b}[0m\r\n\u{1b}[2m— reconnecté —\u{1b}[0m\r\n")
        start()
    }

    func close() {
        generation += 1
        session.removeListener(self)
        if port.shell != 0 { ayah_shell_close(port.shell) }
        port.shell = 0
        for waiter in sizeWaiters { waiter.resume() }
        sizeWaiters = []
        view.removeFromSuperview()
    }

    private func didResize(_ viewport: InMemoryTerminalViewport) {
        guard viewport.columns > 0, viewport.rows > 0 else { return }
        self.viewport = viewport
        for waiter in sizeWaiters { waiter.resume() }
        sizeWaiters = []
    }

    // MARK: Actions

    func focus() {
        DispatchQueue.main.async { [view] in view.acquireProgrammaticFocus() }
    }

    func perform(_ action: String) { _ = surface?.performBindingAction(action) }

    /// Colle la commande. `run` appuie aussi sur Entrée.
    func insert(_ command: String, run: Bool) {
        view.paste(text: command)
        if run { view.sendKey(TerminalKeyPress(.enter)) }
        focus()
    }

    func search(_ text: String) { perform("search:\(text)") }

    func endSearch() {
        isSearching = false
        perform("end_search")
        focus()
    }
}

extension TerminalPane: TerminalSurfaceTitleDelegate, TerminalSurfaceFocusDelegate, TerminalSurfaceBellDelegate,
    TerminalSurfaceSearchDelegate, TerminalSurfaceLifecycleDelegate, TerminalSurfaceOpenURLHandlingDelegate,
    TerminalSurfaceClipboardConfirmationDelegate
{
    func terminalDidChangeTitle(_ title: String) { self.title = title }
    func terminalDidChangeFocus(_ focused: Bool) { if focused { onFocus?() } }
    func terminalDidRingBell() { if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) } }
    func terminalDidStartSearch(needle: String?) { isSearching = true }
    func terminalDidEndSearch() { (searchTotal, searchIndex) = (nil, nil) }
    func terminalDidUpdateSearchTotal(_ total: Int?) { searchTotal = total }
    func terminalDidUpdateSearchSelected(_ selected: Int?) { searchIndex = selected }
    func terminalDidAttachSurface(_ surface: TerminalSurface) { self.surface = surface }
    func terminalDidDetachSurface() { surface = nil }

    func terminalShouldHandleOpenURL(_ url: String, kind _: TerminalOpenURLKind) -> Bool {
        // Le texte vient du serveur : on n'ouvre que des liens web.
        guard let url = URL(string: url), ["http", "https", "mailto"].contains(url.scheme?.lowercased()) else { return false }
        return NSWorkspace.shared.open(url)
    }

    func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardConfirmationRequest) {
        guard request.kind == .paste else { return request.respond(allow: false) }
        let alert = NSAlert()
        alert.messageText = "Coller plusieurs lignes ?"
        alert.informativeText = "Le serveur peut exécuter chaque ligne dès le collage.\n\n" + String(request.contents.prefix(400))
        alert.addButton(withTitle: "Coller")
        alert.addButton(withTitle: "Annuler")
        request.respond(allow: alert.runModal() == .alertFirstButtonReturn)
    }
}
