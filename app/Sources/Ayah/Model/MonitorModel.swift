import AyahCore
import Foundation

/// Relève les mesures d'un serveur toutes les 3 s tant que son onglet est visible.
@MainActor @Observable
final class MonitorModel {
    struct Point { let cpu: Double, memory: Double, down: Double, up: Double }

    let hostID: UUID
    let session: HostSession
    private(set) var stats: ServerStats?
    private(set) var history: [Point] = []
    private(set) var error: String?
    /// Action en cours ou échouée, à montrer en haut de la page.
    private(set) var notice: String?
    private(set) var busy: Set<String> = []

    static let historyLength = 60
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var lastAt = Date.distantPast
    @ObservationIgnored private var count = 0

    init(host: Host, session: HostSession) { (hostID, self.session) = (host.id, session) }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    /// Les services et les conteneurs changent peu : un relevé sur cinq suffit.
    func refresh(full: Bool = false) async {
        let full = full || count % 5 == 0
        do {
            let output = try await session.connect().exec(command: ServerStats.command(full: full), timeoutSecs: 20)
            guard output.stdout.contains("@@df") else {
                throw SshError.Other(message: "Ce serveur ne répond pas aux commandes Unix du tableau de bord.")
            }
            count += 1
            apply(output.stdout, full: full)
            error = nil
        } catch {
            if !Task.isCancelled { self.error = error.text }
        }
    }

    private func apply(_ text: String, full: Bool) {
        var new = ServerStats(text, since: stats)
        let elapsed = Date.now.timeIntervalSince(lastAt)
        if let old = stats {
            if !full { (new.services, new.containers, new.containerError, new.shells) = (old.services, old.containers, old.containerError, old.shells) }
            // Un compteur qui recule signale un redémarrage du serveur.
            func rate(_ now: UInt64, _ before: UInt64) -> Double { now >= before && elapsed < 60 ? Double(now - before) / max(elapsed, 0.1) : 0 }
            if let cpu = new.cpu {
                let memory = new.memoryTotal == 0 ? 0 : Double(new.memoryUsed) / Double(new.memoryTotal)
                history.append(Point(cpu: cpu, memory: memory, down: rate(new.received, old.received), up: rate(new.sent, old.sent)))
                if history.count > Self.historyLength { history.removeFirst() }
            }
        }
        stats = new
        lastAt = .now
    }

    // MARK: Actions

    /// Entoure un nom venu du serveur : il ne peut pas s'échapper de la commande.
    nonisolated static func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    func container(_ verb: String, _ container: ServerStats.Container) {
        run(container.id, "\(verb) \(container.name)") { "PATH=\"$PATH:/usr/local/bin:/opt/homebrew/bin\"; D=docker; command -v docker >/dev/null || D=podman; $D \(verb) \(Self.quote(container.id))" }
    }

    func restart(_ service: ServerStats.Service) {
        let sudo = stats?.isRoot == true ? "" : "sudo -n "
        run(service.id, "redémarrage de \(service.id)") { "\(sudo)systemctl restart \(Self.quote(service.id))" }
    }

    func endShell(_ shell: ServerStats.Shell) {
        guard busy.insert(shell.id).inserted else { return }
        Task {
            do { try await session.connect().endPersistentShell(name: shell.id) } catch { notice = error.text }
            session.forgetShell(shell.id)
            await refresh(full: true)
            busy.remove(shell.id)
        }
    }

    private func run(_ id: String, _ title: String, _ command: () -> String) {
        guard busy.insert(id).inserted else { return }
        let script = "exec /bin/sh -c " + Self.quote(command())
        notice = nil
        Task {
            do {
                let output = try await session.connect().exec(command: script, timeoutSecs: 60)
                if output.exitCode != 0 {
                    let reason = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    notice = reason.contains("password is required") || reason.contains("mot de passe")
                        ? "Échec : \(title). sudo demande un mot de passe : lancez la commande dans un terminal."
                        : "Échec : \(title). \(reason)"
                }
            } catch { notice = error.text }
            await refresh(full: true)
            busy.remove(id)
        }
    }
}
