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

/// Observe la sortie du serveur sur le thread réseau.
final class OutputTap: @unchecked Sendable {
    private let lock = NSLock()
    private var activeRecorder: Recorder?
    private var alternate = false
    private var tail = Data()
    private var scheduled = false
    var onOutput: (@MainActor () -> Void)?

    var recorder: Recorder? {
        get { lock.withLock { activeRecorder } }
        set { lock.withLock { activeRecorder = newValue } }
    }

    /// Vrai dans vim, less, htop… : ils utilisent l'écran alternatif.
    var isAlternateScreen: Bool { lock.withLock { alternate } }

    func reset() { lock.withLock { (alternate, tail) = (false, Data()) } }

    func consume(_ data: Data) {
        let notify = lock.withLock {
            activeRecorder?.output(data)
            // Une séquence peut être coupée entre deux paquets.
            let window = tail + data
            tail = Data(window.suffix(7))
            if let last = window.range(of: Data("\u{1b}[?1049".utf8), options: .backwards), last.upperBound < window.endIndex {
                alternate = window[last.upperBound] == UInt8(ascii: "h")
            }
            defer { scheduled = true }
            return !scheduled
        }
        // Une seule vérification par rafale, après l'analyse par libghostty.
        guard notify else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(3)) { [self] in
            lock.withLock { scheduled = false }
            MainActor.assumeIsolated { onOutput?() }
        }
    }
}

/// Reçoit la sortie d'un shell. Vit jusqu'à `on_exit`.
private final class Sink {
    let output: InMemoryTerminalSession
    let tap: OutputTap
    /// tmux répond déjà aux questions des programmes : une deuxième réponse s'écrirait dans le shell.
    let isMuted: Bool
    let onExit: @Sendable (Int32) -> Void
    init(output: InMemoryTerminalSession, tap: OutputTap, isMuted: Bool, onExit: @escaping @Sendable (Int32) -> Void) {
        (self.output, self.tap, self.isMuted, self.onExit) = (output, tap, isMuted, onExit)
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
    private(set) var isRecording = false
    private(set) var recordingError: String?

    @ObservationIgnored let assistant = Assistant()

    /// Remplacé dans les tests, qui ne doivent ouvrir aucune fenêtre.
    @ObservationIgnored var confirmPaste: (String) -> Bool = { text in
        let alert = NSAlert()
        alert.messageText = "Coller plusieurs lignes ?"
        alert.informativeText = "Le serveur peut exécuter chaque ligne dès le collage.\n\n" + String(text.prefix(400))
        alert.addButton(withTitle: "Coller")
        alert.addButton(withTitle: "Annuler")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Contient le terminal et le calque de l'écho prédictif.
    @ObservationIgnored let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    @ObservationIgnored let tap = OutputTap()
    @ObservationIgnored private(set) lazy var echo = PredictiveEcho(screen: self)
    @ObservationIgnored private let overlay = PredictionOverlay(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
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
    /// Session tmux de ce panneau. nil si l'hôte ne garde pas ses programmes.
    @ObservationIgnored private(set) var shellName: String?
    /// Vrai quand les programmes de ce panneau survivent à une coupure.
    private(set) var isPersistent = false

    @ObservationIgnored var onClose: (() -> Void)?
    @ObservationIgnored var onFocus: (() -> Void)?

    init(host: Host, session: HostSession, shellName: String? = nil) {
        hostID = host.id
        self.session = session
        startupCommand = host.startupCommand.isEmpty ? nil : host.startupCommand
        self.shellName = host.keepsShell ? shellName ?? SavedShell.newName() : nil
        let port = port
        let resized = Resized()
        terminal = InMemoryTerminalSession(
            write: { data in
                port.write(data)
                if Thread.isMainThread {
                    MainActor.assumeIsolated { resized.pane?.didType(data) }
                } else {
                    DispatchQueue.main.async { MainActor.assumeIsolated { resized.pane?.didType(data) } }
                }
            },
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
        for subview in [view, overlay] {
            subview.autoresizingMask = [.width, .height]
            container.addSubview(subview)
        }
        overlay.fontSize = Preferences.shared.fontSize
        echo.onChange = { [weak self] in self?.overlay.predictions = $0 }
        tap.onOutput = { [weak self] in self?.echo.verify() }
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
                let id = try await openShell(on: connection, size)
                guard generation == self.generation else { return ayah_shell_close(id) }
                attach(id, generation)
            } catch {
                if generation == self.generation { state = .failed(error.text) }
            }
        }
    }

    private func openShell(on connection: Connection, _ size: TermSize) async throws -> UInt64 {
        isPersistent = false
        if let shellName, session.missingPersistence == nil {
            switch try await connection.openPersistentShell(size: size, name: shellName, startupCommand: startupCommand) {
            case .open(let id, _):
                isPersistent = true
                session.rememberShell(shellName)
                return id
            case .unavailable(let reason):
                session.missingPersistence = reason
                // Le serveur a pu perdre tmux ou changer : il n'y a plus rien à reprendre.
                session.forgetShell(shellName)
            }
        }
        return try await connection.openShell(size: size, startupCommand: startupCommand)
    }

    private func attach(_ id: UInt64, _ generation: Int) {
        let sink = Sink(output: terminal, tap: tap, isMuted: isPersistent) { [weak self] code in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.shellEnded(code, generation) } }
        }
        // Avant le branchement : les premiers octets comptent aussi.
        tap.reset()
        let context = Unmanaged.passRetained(sink)
        let attached = ayah_shell_attach(id, context.toOpaque(), { context, bytes, count in
            guard let context, let bytes else { return }
            let sink = Unmanaged<Sink>.fromOpaque(context).takeUnretainedValue()
            let data = Data(bytes: bytes, count: count)
            if sink.isMuted { sink.output.receiveReplay(data) } else { sink.output.receive(data) }
            sink.tap.consume(data)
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
        echo.reset()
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
        if let shellName { session.forgetShell(shellName) }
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

    /// `keepingShell` laisse les programmes tourner sur le serveur.
    func close(keepingShell: Bool = false) {
        if !keepingShell, let shellName {
            if isPersistent { session.endShell(shellName) }
            // Sans connexion, la session reste là-bas : on garde de quoi la reprendre.
            if session.isConnected { session.forgetShell(shellName) }
        }
        shellName = nil
        generation += 1
        session.removeListener(self)
        if port.shell != 0 { ayah_shell_close(port.shell) }
        port.shell = 0
        for waiter in sizeWaiters { waiter.resume() }
        sizeWaiters = []
        stopRecording()
        echo.reset()
        container.removeFromSuperview()
    }

    private func didResize(_ viewport: InMemoryTerminalViewport) {
        guard viewport.columns > 0, viewport.rows > 0 else { return }
        self.viewport = viewport
        echo.reset()
        tap.recorder?.resize(columns: Int(viewport.columns), rows: Int(viewport.rows))
        for waiter in sizeWaiters { waiter.resume() }
        sizeWaiters = []
    }

    // MARK: Écho prédictif

    private func didType(_ data: Data) {
        let latency = session.latency ?? 0
        let isUseful = switch Preferences.shared.predictiveEcho {
        case "always": true
        case "never": false
        default: latency >= 30
        }
        guard isUseful, state == .running, !tap.isAlternateScreen else { return echo.reset() }
        echo.latency = latency
        echo.typed(data)
    }

    // MARK: Enregistrement

    func startRecording(title: String) {
        guard !isRecording, let viewport else { return }
        do {
            tap.recorder = try Recorder(
                url: Recording.newURL(for: title), title: title, columns: Int(viewport.columns), rows: Int(viewport.rows),
                screen: terminal.readViewportText() ?? ""
            )
            (isRecording, recordingError) = (true, nil)
        } catch { recordingError = error.localizedDescription }
    }

    func stopRecording() {
        guard isRecording else { return }
        let recorder = tap.recorder
        tap.recorder = nil
        recorder?.stop()
        isRecording = false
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

    /// Insère une commande proposée par l'assistant. Une commande de plusieurs lignes
    /// demande confirmation si le shell risque de l'exécuter dès le collage.
    func insertSuggestion(_ command: String) {
        view.pasteWithProtection(text: command.trimmingCharacters(in: .newlines))
        focus()
    }

    /// Tout le texte gardé, historique compris.
    var history: String { surface?.readScreenText() ?? "" }

    /// Texte visible, sans les lignes vides du bas.
    var screenText: String { (terminal.readViewportText() ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    func search(_ text: String) { perform("search:\(text)") }

    func endSearch() {
        isSearching = false
        perform("end_search")
        focus()
    }
}

extension TerminalPane: @preconcurrency PredictiveEcho.Screen {
    var columns: Int { Int(viewport?.columns ?? 0) }

    /// Case du curseur, déduite de la position que libghostty donne aux méthodes de saisie.
    var cursor: PredictiveEcho.Cell? {
        let cell = overlay.cellSize
        guard surface != nil, let window = view.window, cell.width > 0, cell.height > 0 else { return nil }
        let point = view.convert(window.convertPoint(fromScreen: view.firstRect(forCharacterRange: NSRange(), actualRange: nil).origin), from: nil)
        let column = Int(((point.x - Preferences.terminalPadding.x) / cell.width + 0.01).rounded(.down))
        let row = Int(((view.bounds.height - point.y - Preferences.terminalPadding.y) / cell.height).rounded()) - 1
        guard row >= 0, column >= 0, row < Int(viewport?.rows ?? 0), column <= columns else { return nil }
        return .init(row: row, column: column)
    }

    func character(at cell: PredictiveEcho.Cell) -> Character {
        let lines = (terminal.readViewportText() ?? "").split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.indices.contains(cell.row) else { return " " }
        // libghostty retire les espaces en fin de ligne.
        return lines[cell.row].dropFirst(cell.column).first ?? " "
    }
}

extension TerminalPane: TerminalSurfaceTitleDelegate, TerminalSurfaceFontSizeDelegate, TerminalSurfaceGridResizeDelegate, TerminalSurfaceFocusDelegate, TerminalSurfaceBellDelegate,
    TerminalSurfaceSearchDelegate, TerminalSurfaceLifecycleDelegate, TerminalSurfaceOpenURLHandlingDelegate,
    TerminalSurfaceClipboardConfirmationDelegate
{
    func terminalDidChangeTitle(_ title: String) { self.title = title }
    func terminalDidResize(_ size: TerminalGridMetrics) {
        let scale = view.window?.backingScaleFactor ?? 2
        overlay.cellSize = CGSize(width: Double(size.cellWidthPixels) / scale, height: Double(size.cellHeightPixels) / scale)
        echo.reset()
    }

    func terminalDidChangeFontSize(_ fontSize: Float) { overlay.fontSize = CGFloat(fontSize) }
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
        request.respond(allow: confirmPaste(request.contents))
    }
}
