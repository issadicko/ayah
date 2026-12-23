@testable import Ayah
import AppKit
import AyahCore
import GhosttyTerminal
import XCTest

/// Chaîne complète : clavier, libghostty, moteur Rust, sshd local, affichage.
@MainActor
final class LiveTests: XCTestCase {
    private var directory: URL!
    private var sshd: Process!
    private var port: UInt16 = 0
    private var store: Store!
    private var workspace: Workspace!
    private var window: NSWindow!
    private var proxy: Process?

    override func setUp() async throws {
        _ = NSApplication.shared
        directory = URL(fileURLWithPath: "/private/tmp/ayah-test-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in ["host", "user"] { try run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", file(name)]) }
        port = UInt16.random(in: 40000...60000)
        try """
        Port \(port)
        ListenAddress 127.0.0.1
        HostKey \(file("host"))
        AuthorizedKeysFile \(file("user.pub"))
        PidFile none
        StrictModes no
        UsePAM no
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        Subsystem sftp /usr/libexec/sftp-server
        """.write(toFile: file("sshd_config"), atomically: true, encoding: .utf8)
        try startServer()
        setenv("AYAH_KNOWN_HOSTS", file("known_hosts"), 1)
        store = Store(path: file("db.sqlite"))
        workspace = Workspace(store: store)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
    }

    override func tearDown() async throws {
        for tab in workspace.tabs { workspace.close(tab) }
        window.close()
        proxy?.terminate()
        stopServer()
        try? FileManager.default.removeItem(at: directory)
    }

    private func file(_ name: String) -> String { directory.appending(path: name).path }

    private func run(_ tool: String, _ arguments: [String]) throws {
        let process = try Process.run(URL(fileURLWithPath: tool), arguments: arguments)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func startServer() throws {
        sshd = Process()
        sshd.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        sshd.arguments = ["-D", "-f", file("sshd_config")]
        sshd.standardError = FileHandle.nullDevice
        try sshd.run()
        usleep(200_000)
    }

    /// Tue sshd et ses sessions, comme une panne du serveur.
    private func stopServer() {
        guard sshd.isRunning else { return }
        let script = "kill_tree() { for c in $(pgrep -P $1); do kill_tree $c; done; kill -9 $1; }; kill_tree \(sshd.processIdentifier)"
        let killer = try? Process.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        killer?.waitUntilExit()
        sshd.waitUntilExit()
    }

    private func makeHost(command: String) -> Ayah.Host {
        var host = Host(address: "127.0.0.1", port: port)
        host.keyPaths = [file("user.pub").replacingOccurrences(of: ".pub", with: "")]
        host.useAgent = false
        host.startupCommand = command
        store.save(host)
        return host
    }

    /// Relais TCP qui retarde chaque sens de 60 ms, comme un serveur à 120 ms.
    private func startSlowProxy() throws -> UInt16 {
        let listen = port - 2
        let script = """
        import socket, sys, threading, time, queue
        def pump(a, b):
            q = queue.Queue()
            def out():
                while True:
                    at, data = q.get()
                    time.sleep(max(0, at - time.time()))
                    try: b.sendall(data)
                    except OSError: return
                    if not data: return
            threading.Thread(target=out, daemon=True).start()
            while True:
                try: data = a.recv(65536)
                except OSError: data = b''
                q.put((time.time() + 0.06, data))
                if not data: return
        s = socket.create_server(('127.0.0.1', int(sys.argv[1])))
        while True:
            c, _ = s.accept()
            u = socket.create_connection(('127.0.0.1', int(sys.argv[2])))
            for x in (c, u): x.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            threading.Thread(target=pump, args=(c, u), daemon=True).start()
            threading.Thread(target=pump, args=(u, c), daemon=True).start()
        """
        proxy = try Process.run(URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-c", script, "\(listen)", "\(port)"])
        for _ in 0..<50 {
            let probe = try Process.run(URL(fileURLWithPath: "/usr/bin/nc"), arguments: ["-z", "127.0.0.1", "\(listen)"])
            probe.waitUntilExit()
            if probe.terminationStatus == 0 { return listen }
            usleep(100_000)
        }
        XCTFail("le relais n'a pas démarré")
        return listen
    }

    private func type(_ text: String, in pane: TerminalPane) {
        for character in text { pane.view.sendKey(TerminalKeyPress(typing: character)!) }
    }

    private func wait(_ what: String, seconds: Double = 8, _ condition: () throws -> Bool) async throws {
        let end = Date.now.addingTimeInterval(seconds)
        while try !condition() {
            if Date.now > end { XCTFail("délai dépassé : \(what)"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func open(_ host: Ayah.Host) async throws -> TerminalPane {
        workspace.openTerminal(host)
        let pane = workspace.currentPane!
        show(pane)
        try await wait("question sur la clé") { pane.session.question != nil || pane.state == .running }
        if case .hostKey(let info, let reply) = pane.session.question {
            XCTAssertTrue(info.fingerprint.hasPrefix("SHA256:"))
            reply(true)
        }
        try await wait("terminal ouvert") { pane.state == .running }
        return pane
    }

    private func show(_ pane: TerminalPane) {
        pane.container.frame = window.contentView!.bounds
        window.contentView!.addSubview(pane.container)
        window.orderFrontRegardless()
        pane.view.acquireProgrammaticFocus()
    }

    private func text(_ pane: TerminalPane) -> String { pane.terminal.readViewportText() ?? "" }

    func testTypingSplittingAndReconnecting() async throws {
        let host = makeHost(command: "echo PRET; exec /bin/sh")
        let pane = try await open(host)
        try await wait("bannière") { text(pane).contains("PRET") }
        pane.insert("echo $((40+2))x", run: true)
        try await wait("résultat") { text(pane).contains("42x") }

        // Le deuxième panneau partage la connexion : aucune nouvelle question.
        workspace.split(.horizontal)
        let second = workspace.currentPane!
        XCTAssertFalse(second === pane)
        show(second)
        try await wait("deuxième terminal") { second.state == .running }
        XCTAssertTrue(second.session === pane.session)
        workspace.close(second)
        XCTAssertTrue(workspace.currentPane === pane)

        // Panne : l'historique reste, puis un nouveau shell s'ouvre seul.
        stopServer()
        try await wait("coupure vue") { !pane.session.isConnected }
        XCTAssertTrue(text(pane).contains("42x"))
        try startServer()
        try await wait("reconnexion", seconds: 15) { pane.session.isConnected && pane.state == .running }
        XCTAssertTrue(text(pane).contains("42x"))
        XCTAssertTrue(text(pane).contains("reconnecté"))
        pane.insert("echo $((50+5))y", run: true)
        try await wait("shell après reconnexion") { text(pane).contains("55y") }
    }

    func testFilesUploadDownloadAndConflict() async throws {
        let host = makeHost(command: "")
        let source = directory.appending(path: "source"), target = directory.appending(path: "target")
        for url in [source, target] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        try "bonjour".write(to: source.appending(path: "a.txt"), atomically: true, encoding: .utf8)

        workspace.openFiles(host)
        guard case .files(let model) = workspace.current!.content else { return XCTFail() }
        try await wait("question") { model.session.question != nil }
        if case .hostKey(_, let reply) = model.session.question { reply(true) }
        try await wait("dossier distant") { !model.remote.path.isEmpty }
        model.openRemote(target.path)
        try await wait("dossier cible") { model.remote.path == target.path }
        model.openLocal(source.path)
        model.upload([source.appending(path: "a.txt").path])
        try await wait("envoi") { model.remote.items.map(\.name) == ["a.txt"] }
        XCTAssertNil(model.transfers[0].error)

        model.download([target.appending(path: "a.txt").path])
        XCTAssertEqual(model.conflict?.names, ["a.txt"], "rien n'est écrasé sans accord")
        XCTAssertEqual(model.transfers.count, 1)
        model.conflict?.proceed()
        try await wait("téléchargement") { model.transfers.count == 2 && model.transfers[0].isFinished }
        XCTAssertNil(model.transfers[0].error)
    }

    /// Clé de la Secure Enclave, de la création à la connexion.
    func testEnclaveKeyOpensASession() async throws {
        try XCTSkipUnless(EnclaveKey.isAvailable)
        try XCTSkipIf(EnclaveKey.isScreenLocked, "la puce refuse de créer une clé sur un Mac verrouillé")
        let key = try EnclaveKey(name: "puce", needsPresence: false)
        store.add(key)
        let authorized = try String(contentsOfFile: file("user.pub"), encoding: .utf8)
        try (authorized + key.publicKey + "\n").write(toFile: file("user.pub"), atomically: true, encoding: .utf8)
        var host = makeHost(command: "echo ok; exec sleep 30")
        host.keyPaths = [key.path]
        store.save(host)
        let pane = try await open(host)
        try await wait("session ouverte par la puce") { text(pane).contains("ok") }
    }

    private func openFiles(at folder: URL) async throws -> FilesModel {
        workspace.openFiles(makeHost(command: ""))
        guard case .files(let model) = workspace.current!.content else { throw CancellationError() }
        try await wait("question") { model.session.question != nil }
        if case .hostKey(_, let reply) = model.session.question { reply(true) }
        try await wait("dossier distant") { !model.remote.path.isEmpty }
        model.openRemote(folder.path)
        try await wait("dossier ouvert") { model.remote.path == folder.path }
        return model
    }

    func testEditedFileGoesBackAndConflictsAreAsked() async throws {
        let folder = directory.appending(path: "site")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let remote = folder.appending(path: "app.conf")
        try "v1".write(to: remote, atomically: true, encoding: .utf8)
        let model = try await openFiles(at: folder)
        let edits = model.session.edits
        var opened: [URL] = []
        edits.openEditor = { opened.append($0) }
        edits.open(remote.path)
        try await wait("ouverture") { !opened.isEmpty }
        let local = opened[0], edit = edits.items[0]
        XCTAssertEqual(try String(contentsOf: local, encoding: .utf8), "v1")

        // L'onglet fermé, l'édition continue. `atomically` remplace le fichier, comme beaucoup d'éditeurs.
        workspace.closeCurrent()
        XCTAssertTrue(model.session.isConnected)
        try "version 2".write(to: local, atomically: true, encoding: .utf8)
        try await wait("envoi") { try String(contentsOf: remote, encoding: .utf8) == "version 2" && edit.state == .synced }

        // Quelqu'un change le fichier sur le serveur : rien n'est écrasé sans accord.
        try "du serveur, plus long".write(to: remote, atomically: true, encoding: .utf8)
        try "ma version".write(to: local, atomically: true, encoding: .utf8)
        try await wait("conflit") { edit.state == .conflict }
        XCTAssertEqual(try String(contentsOf: remote, encoding: .utf8), "du serveur, plus long")
        edits.overwrite(edit)
        try await wait("version choisie") { try String(contentsOf: remote, encoding: .utf8) == "ma version" && edit.state == .synced }
        edits.close(edit)
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.path))
    }

    func testDragToTheFinderDownloadsTheFile() async throws {
        let folder = directory.appending(path: "site")
        try FileManager.default.createDirectory(at: folder.appending(path: "img"), withIntermediateDirectories: true)
        try "bonjour".write(to: folder.appending(path: "été.txt"), atomically: true, encoding: .utf8)
        try "x".write(to: folder.appending(path: "img/a.png"), atomically: true, encoding: .utf8)
        let model = try await openFiles(at: folder)
        for (name, isDirectory, inside) in [("été.txt", false, ""), ("img", true, "a.png")] {
            let provider = NSItemProvider()
            let drag = RemoteDrag(hostID: model.hostID, path: folder.appending(path: name).path, isDirectory: isDirectory)
            provider.register(drag)
            XCTAssertEqual(provider.suggestedName, name)
            let type = isDirectory ? "public.folder" : "public.data"
            XCTAssertTrue(provider.registeredTypeIdentifiers.contains(type), "\(provider.registeredTypeIdentifiers)")
            let copy = directory.appending(path: "reçu-" + name)
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                    done.resume(with: Result { if let error { throw error }; try FileManager.default.copyItem(at: url!, to: copy) })
                }
            }
            let file = inside.isEmpty ? copy : copy.appending(path: inside)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), isDirectory ? "x" : "bonjour")
        }
    }

    func testFolderSyncTrashesOnTheMacOnlyAfterSuccess() async throws {
        let folder = directory.appending(path: "site"), local = directory.appending(path: "ici")
        for url in [folder, local] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        try "neuf".write(to: folder.appending(path: "neuf.txt"), atomically: true, encoding: .utf8)
        try "vieux".write(to: local.appending(path: "ayah-test-vieux.txt"), atomically: true, encoding: .utf8)
        let model = try await openFiles(at: folder)
        var options = FilesModel.SyncOptions(local: local.path, remote: folder.path)
        (options.toServer, options.deletesExtra) = (false, true)
        let plan = try await model.plan(options)
        XCTAssertEqual(plan.actions.count, 2)
        let trash = FilesModel.trash
        var trashed: [String] = []
        FilesModel.trash = { trashed.append($0.lastPathComponent); try FileManager.default.removeItem(at: $0) }
        defer { FilesModel.trash = trash }
        model.sync(options, plan)
        try await wait("synchronisé") { model.transfers.first?.isFinished == true }
        XCTAssertNil(model.transfers[0].error)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: local.path), ["neuf.txt"])
        XCTAssertEqual(trashed, ["ayah-test-vieux.txt"])
        let again = try await model.plan(options)
        XCTAssertTrue(again.actions.isEmpty)
    }

    /// Un serveur qui redémarre tue les shells, puis coupe le réseau un peu après.
    func testTerminalReturnsWhenTheServerKillsTheShellFirst() async throws {
        let pane = try await open(makeHost(command: "echo PID=$$.; exec sleep 60"))
        try await wait("pid") { text(pane).contains(".") && text(pane).contains("PID=") }
        let pid = text(pane).components(separatedBy: "PID=")[1].prefix { $0.isNumber }
        try await Task.sleep(for: .seconds(2.1))
        try run("/bin/kill", ["-9", String(pid)])
        try await wait("shell mort") { pane.state == .ended(-1) }
        XCTAssertEqual(workspace.tabs.count, 1, "l'onglet reste ouvert")
        stopServer()
        try await wait("coupure") { !pane.session.isConnected }
        try startServer()
        try await wait("retour", seconds: 15) { pane.state == .running }
    }

    func testPredictiveEchoShowsTextEarlyAndNeverAPassword() async throws {
        var host = makeHost(command: "printf 'A> '; read a; stty -echo; printf 'P> '; read b; stty echo; printf '<%s>\\nB> ' $b; read c; exec sleep 60")
        host.port = try startSlowProxy()
        store.save(host)
        let pane = try await open(host)
        try await wait("latence mesurée") { (pane.session.latency ?? 0) > 100 }
        try await wait("invite") { text(pane).contains("A>") }

        // Le premier caractère attend la confirmation, les suivants s'affichent tout de suite.
        type("a", in: pane)
        try await wait("prédiction") { pane.echo.pending.count == 1 }
        XCTAssertTrue(pane.echo.visible.isEmpty)
        try await wait("premier écho confirmé") { pane.echo.isConfident && pane.echo.pending.isEmpty }
        type("bcd", in: pane)
        try await wait("prédictions affichées", seconds: 0.08) { pane.echo.visible.count == 3 }
        XCTAssertEqual(String(pane.echo.visible.map(\.character)), "bcd")
        XCTAssertFalse(text(pane).contains("bcd"), "le serveur n'a pas encore répondu")
        try await wait("écho réel") { text(pane).contains("A> abcd") && pane.echo.pending.isEmpty }
        XCTAssertTrue(pane.echo.isConfident)

        pane.view.sendKey(TerminalKeyPress(.enter))
        try await wait("invite du mot de passe") { text(pane).contains("P>") }
        for character in "secret" {
            type(String(character), in: pane)
            XCTAssertTrue(pane.echo.visible.isEmpty, "un mot de passe ne s'affiche jamais")
            try await Task.sleep(for: .milliseconds(150))
        }
        pane.view.sendKey(TerminalKeyPress(.enter))
        try await wait("mot de passe reçu") { text(pane).contains("<secret>") }
    }

    func testSuggestionsNeverRunByThemselves() async throws {
        let pane = try await open(makeHost(command: "PS1='$ ' exec /bin/sh -i"))
        try await wait("invite") { text(pane).contains("$") }
        XCTAssertFalse(pane.screenText.hasSuffix("\n"))
        pane.insertSuggestion("echo $((40+2))\n")
        try await wait("commande insérée") { text(pane).contains("echo $((40+2))") }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(text(pane).contains("42"), text(pane))
        // Ce shell exécuterait chaque ligne dès le collage : rien ne part sans confirmation.
        var asked: [String] = []
        pane.confirmPaste = { asked.append($0); return false }
        pane.insertSuggestion("echo $((50+5))\necho $((60+6))\n")
        try await wait("confirmation") { !asked.isEmpty }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(asked, ["echo $((50+5))\necho $((60+6))"])
        XCTAssertFalse(text(pane).contains("50+5"), text(pane))
    }

    func testRecordingReplaysWhatTheServerSent() async throws {
        let pane = try await open(makeHost(command: "echo AVANT; read x; printf 'été \\033[31mrouge\\033[0m\\n'; exec sleep 60"))
        try await wait("avant") { text(pane).contains("AVANT") }
        let url = directory.appending(path: "essai.cast")
        let recorder = try Recorder(url: url, title: "labo", columns: 80, rows: 24, screen: text(pane))
        pane.tap.recorder = recorder
        pane.view.sendKey(TerminalKeyPress(.enter))
        try await wait("rouge") { text(pane).contains("rouge") }
        pane.tap.recorder = nil
        recorder.stop()
        let recording = try XCTUnwrap(Recording(url: url))
        XCTAssertEqual([recording.title, "\(recording.columns)x\(recording.rows)"], ["labo", "80x24"])
        let output = try recording.events().map(\.text).joined()
        XCTAssertTrue(output.contains("AVANT") && output.contains("été \u{1b}[31mrouge"), output)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testPlayerShowsTheEndAndGoesBack() async throws {
        let url = directory.appending(path: "lecture.cast")
        let lines = ["{\"version\":2,\"width\":80,\"height\":24}", "[0.1,\"o\",\"debut\\r\\n\"]", "[0.3,\"r\",\"60x24\"]", "[0.5,\"o\",\"fin\\r\\n\"]"]
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        let player = try Player(XCTUnwrap(Recording(url: url)))
        window.contentView!.addSubview(player.view)
        try await wait("fin de lecture") { !player.isPlaying }
        try await wait("dernière image") { player.screenText.contains("fin") }
        XCTAssertTrue(player.screenText.contains("debut"), player.screenText)
        player.seek(0.2)
        try await wait("retour en arrière") { player.screenText.contains("debut") && !player.screenText.contains("fin") }
        player.stop()
    }

    func testTunnelOpensOnceAndReturnsAfterAnOutage() async throws {
        var host = makeHost(command: "")
        var tunnel = Tunnel()
        (tunnel.bindPort, tunnel.targetPort, tunnel.autoStart) = (port - 1, port, true)
        host.tunnels = [tunnel]
        store.save(host)
        let session = store.session(host.id)
        // L'utilisateur active le tunnel pendant que la connexion le démarre aussi.
        let start = Task { await session.startTunnel(tunnel) }
        try await wait("question") { session.question != nil }
        if case .hostKey(_, let reply) = session.question { reply(true) }
        await start.value
        try await wait("tunnel ouvert") { session.forwards[tunnel.id] != nil }
        XCTAssertNil(session.tunnelErrors[tunnel.id])

        stopServer()
        try await wait("tunnel coupé") { session.forwards.isEmpty }
        try startServer()
        try await wait("tunnel rétabli", seconds: 15) { session.forwards[tunnel.id] != nil }
        XCTAssertNil(session.tunnelErrors[tunnel.id])
        session.disconnect()
    }

    /// De la touche au caractère présent dans la grille du terminal.
    func testKeystrokeToGridLatency() async throws {
        let pane = try await open(makeHost(command: "stty raw -echo; printf 'PRET\\r\\n'; cat"))
        try await wait("prêt") { text(pane).contains("PRET") }
        try await Task.sleep(for: .milliseconds(300))
        var times: [Double] = []
        for index in 0..<200 {
            let letter = ["a", "b"][index % 2]
            let start = DispatchTime.now().uptimeNanoseconds
            pane.view.sendKey(TerminalKeyPress(typing: Character(letter))!)
            while !text(pane).trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(letter) {
                if DispatchTime.now().uptimeNanoseconds - start > 1_000_000_000 { return XCTFail("écho perdu, n° \(index)") }
            }
            times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            try await Task.sleep(for: .milliseconds(5))
        }
        times.sort()
        print(String(format: "LATENCE touche → grille : médiane %.2f ms, p95 %.2f ms", times[100], times[190]))
        XCTAssertLessThan(times[100], 8)
    }
}
