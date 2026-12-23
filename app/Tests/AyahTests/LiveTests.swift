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

    private func wait(_ what: String, seconds: Double = 8, _ condition: () -> Bool) async throws {
        let end = Date.now.addingTimeInterval(seconds)
        while !condition() {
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
        pane.view.frame = window.contentView!.bounds
        window.contentView!.addSubview(pane.view)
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
