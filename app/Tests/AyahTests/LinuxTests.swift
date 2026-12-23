@testable import Ayah
import AppKit
import AyahCore
import XCTest

/// Tests contre un vrai Linux. `scripts/test-linux.sh` lance le serveur dans Docker.
@MainActor
final class LinuxTests: XCTestCase {
    private var store: Store!
    private var workspace: Workspace!
    private var window: NSWindow!
    private var directory: URL!
    private var host: Ayah.Host!
    private var key = ""

    override func setUp() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let port = environment["AYAH_LINUX_PORT"].flatMap(UInt16.init), let key = environment["AYAH_LINUX_KEY"] else {
            throw XCTSkip("scripts/test-linux.sh prépare le serveur de ces tests")
        }
        _ = NSApplication.shared
        self.key = key
        directory = URL(fileURLWithPath: "/private/tmp/ayah-linux-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        setenv("AYAH_KNOWN_HOSTS", directory.appending(path: "known_hosts").path, 1)
        relaunch()
        host = Host(address: "127.0.0.1", port: port, user: "moi")
        host.keyPaths = [key]
        host.useAgent = false
        store.save(host)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
    }

    override func tearDown() async throws {
        guard directory != nil else { return }
        for tab in workspace.tabs { workspace.close(tab) }
        window.close()
        _ = try? remote("tmux -L ayah kill-server")
        try? FileManager.default.removeItem(at: directory)
    }

    /// Repart de la base sur disque, comme après avoir quitté l'app.
    private func relaunch() {
        store = Store(path: directory.appending(path: "db.sqlite").path)
        workspace = Workspace(store: store)
    }

    @discardableResult
    private func remote(_ command: String) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-p", "\(host.port)", "-i", key, "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-o", "LogLevel=ERROR", "moi@127.0.0.1", command]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func sessions() throws -> Int { try remote("tmux -L ayah list-sessions 2>/dev/null").split(separator: "\n").count }

    private func open(_ host: Ayah.Host) async throws -> TerminalPane {
        workspace.openTerminal(host)
        let pane = workspace.currentPane!
        pane.container.frame = window.contentView!.bounds
        window.contentView!.addSubview(pane.container)
        try await wait("shell ouvert") {
            if case .hostKey(_, let reply) = pane.session.question { reply(true) }
            return pane.state == .running
        }
        return pane
    }

    private func text(_ pane: TerminalPane) -> String { pane.terminal.readViewportText() ?? "" }

    private func wait(_ what: String, seconds: Double = 8, _ condition: () throws -> Bool) async throws {
        let limit = Date.now.addingTimeInterval(seconds)
        while try !condition() {
            guard Date.now < limit else {
                XCTFail("délai dépassé : \(what)\n\(workspace.currentPane.map(text) ?? "")")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testProgramsSurviveACutAndTheirOutputComesBack() async throws {
        let pane = try await open(host)
        XCTAssertTrue(pane.isPersistent)
        // Le programme écrit pendant la coupure.
        pane.insert("n=$((40+2)); for i in $(seq 1 120); do echo ligne-$i; [ $i = 40 ] && sleep 3; done; echo fin-$n", run: true)
        try await wait("début") { text(pane).contains("ligne-40") }
        try remote("pkill -KILL -u moi sshd; true")
        try await wait("coupure vue") { !pane.session.isConnected }
        try await wait("fin du programme", seconds: 15) { text(pane).contains("fin-42") }
        XCTAssertTrue(pane.session.isConnected)
        let all = pane.history
        for i in [1, 39, 41, 80, 120] { XCTAssertEqual(all.components(separatedBy: "ligne-\(i)\n").count, 2, "ligne-\(i) une seule fois") }
        // Même shell : la variable existe encore. L'utilisateur garde Ctrl-B et son propre tmux.
        pane.insert("echo [$n$TMUX]", run: true)
        try await wait("même shell") { text(pane).contains("[42]") }
        XCTAssertEqual(try sessions(), 1)
    }

    func testSessionReturnsAfterQuittingAndEndsWithItsTab() async throws {
        let first = try await open(host)
        first.insert("mot=retrouvé", run: true)
        try await wait("saisie") { text(first).contains("retrouvé") }
        XCTAssertEqual(store.shells.count, 1)
        // Quitter l'app coupe la connexion sans rien fermer.
        first.session.disconnect()
        relaunch()
        let second = try await open(host)
        second.insert("echo \"<$mot>\"", run: true)
        try await wait("session reprise") { text(second).contains("<retrouvé>") }

        // Un deuxième onglet ouvre une autre session.
        let third = try await open(host)
        XCTAssertNotEqual(third.shellName, second.shellName)
        XCTAssertEqual(try sessions(), 2)
        workspace.detachCurrent()
        try await wait("détachée") { try sessions() == 2 }
        XCTAssertEqual(store.shells.count, 2)
        // Fermer un onglet termine sa session, même si la connexion se ferme aussitôt.
        workspace.closeCurrent()
        try await wait("session terminée") { try sessions() == 1 }
        XCTAssertEqual(store.shells.count, 1)
    }

    /// Un programme rapide ne perd aucune ligne, et les questions des programmes n'ont qu'une réponse.
    func testFastOutputIsCompleteAndFullScreenProgramsReturn() async throws {
        let pane = try await open(host)
        pane.insert("awk 'BEGIN{for(i=1;i<=5000;i++)print \"n\" i}'; echo ok-$((1+1))", run: true)
        try await wait("5000 lignes") { text(pane).contains("ok-2") }
        let lines = pane.history.split(separator: "\n").filter { $0.hasPrefix("n") && Int($0.dropFirst()) != nil }
        XCTAssertEqual(lines.count, 5000)
        pane.insert("clear; printf '\\033[6n'; IFS= read -rs -d R x; echo \"rep:${x#?}\"; IFS= read -rs -t 1 -n 1 y; echo \"reste:[$y]\"", run: true)
        try await wait("réponse unique") { text(pane).contains("reste:[") }
        XCTAssertTrue(text(pane).contains("reste:[]"), text(pane))

        pane.insert("seq 1 900 > f; less f", run: true)
        try await wait("less") { text(pane).hasPrefix("1\n2\n") && pane.tap.isAlternateScreen }
        try remote("pkill -KILL -u moi sshd; true")
        try await wait("coupure") { !pane.session.isConnected }
        try await wait("less revient", seconds: 12) { pane.state == .running && text(pane).hasPrefix("1\n2\n") && pane.tap.isAlternateScreen }
        pane.view.sendKey(.init(typing: "q")!)
        try await wait("écran normal") { text(pane).contains("reste:[]") && !pane.tap.isAlternateScreen }
    }

    /// Une coupure laisse un client tmux orphelin. Il ne doit pas bloquer les sessions suivantes.
    func testOrphanedClientDoesNotBlockTheNextSession() async throws {
        let pane = try await open(host)
        pane.insert("echo prêt", run: true)
        try await wait("prêt") { text(pane).contains("prêt") }
        Preferences.shared.autoReconnect = false
        defer { Preferences.shared.autoReconnect = true }
        try remote("pkill -KILL -u moi sshd; true")
        try await wait("coupure") { !pane.session.isConnected }
        try remote("tmux -L ayah kill-server")
        workspace.closeCurrent()
        let next = try await open(host)
        next.insert("echo $((40+2))", run: true)
        try await wait("nouvelle session") { text(next).contains("42") }
    }

    /// Fermer un onglet arrête aussi un programme plein écran, sans bloquer tmux.
    func testClosingATabWithARunningPagerLeavesTmuxUsable() async throws {
        let pane = try await open(host)
        pane.insert("seq 1 900 > f; busybox less f", run: true)
        try await wait("less") { text(pane).hasPrefix("1\n2\n") }
        workspace.closeCurrent()
        try await wait("session terminée") { try remote("pgrep tmux").isEmpty }
        let next = try await open(host)
        XCTAssertTrue(next.isPersistent)
    }

    func testMonitorReadsLinuxAndListsSessions() async throws {
        let pane = try await open(host)
        workspace.openMonitor(host)
        guard case .monitor(let model) = workspace.current!.content else { return XCTFail() }
        await model.refresh()
        try await Task.sleep(for: .milliseconds(300))
        await model.refresh(full: true)
        let stats = try XCTUnwrap(model.stats, model.error ?? "")
        XCTAssertTrue(stats.system.hasPrefix("Alpine"), stats.system)
        XCTAssertNotNil(stats.cpu)
        XCTAssertGreaterThan(stats.memoryUsed, 1 << 20)
        XCTAssertEqual(stats.disks.first?.mount, "/")
        XCTAssertFalse(stats.processes.isEmpty)
        XCTAssertNil(stats.services)
        XCTAssertNil(stats.containers)
        XCTAssertEqual(stats.shells?.first?.id, pane.shellName)
        XCTAssertEqual(stats.shells?.first?.isAttached, true)
        XCTAssertEqual(model.history.count, 1)
        model.endShell(stats.shells![0])
        try await wait("session terminée") { model.stats?.shells?.isEmpty == true }
    }

    func testStartupCommandWithQuotesAndNormalExit() async throws {
        host.startupCommand = #"printf '%s|' "l'été" "$((6*7))"; read x"#
        store.save(host)
        let pane = try await open(host)
        try await wait("commande") { text(pane).contains("l'été|42|") }
        try await Task.sleep(for: .seconds(2))
        pane.view.sendKey(.init(.enter))
        try await wait("onglet fermé") { workspace.tabs.isEmpty }
        XCTAssertTrue(store.shells.isEmpty)
    }

    func testPersistenceCanBeTurnedOff() async throws {
        host.persists = false
        store.save(host)
        workspace.openTerminal(host)
        let pane = workspace.currentPane!
        window.contentView!.addSubview(pane.container)
        try await wait("shell") {
            if case .hostKey(_, let reply) = pane.session.question { reply(true) }
            return text(pane).contains("$")
        }
        XCTAssertFalse(pane.isPersistent)
        XCTAssertEqual(try sessions(), 0)
    }
}
