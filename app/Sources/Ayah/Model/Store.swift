import AyahCore
import Foundation

@MainActor @Observable
final class Store {
    private(set) var hosts: [Host] = []
    private(set) var snippets: [Snippet] = []
    /// Erreur d'enregistrement à montrer à l'utilisateur.
    var saveError: String?

    @ObservationIgnored private var sessions: [UUID: HostSession] = [:]
    @ObservationIgnored private let database: Database?

    init(path: String? = nil) {
        var opened: Database?
        do {
            let database = try Database(path: path ?? ProcessInfo.processInfo.environment["AYAH_DB"] ?? Database.defaultPath())
            hosts = try database.load(Host.self, kind: "host")
            snippets = try database.load(Snippet.self, kind: "snippet")
            opened = database
        } catch {
            // Sans lecture complète, on n'écrit rien : on risquerait d'écraser des données.
            saveError = error.localizedDescription
        }
        database = opened
        sort()
    }

    private func sort() {
        hosts.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        snippets.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func persist(_ action: (Database) throws -> Void) {
        guard let database else { return }
        do { try action(database) } catch { saveError = error.localizedDescription }
    }

    // MARK: Hôtes

    var groups: [String] { Set(hosts.map(\.group)).filter { !$0.isEmpty }.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

    func host(_ id: UUID) -> Host? { hosts.first { $0.id == id } }

    func save(_ host: Host) {
        hosts.removeAll { $0.id == host.id }
        hosts.append(host)
        sort()
        persist { try $0.save(host, kind: "host", id: host.id) }
    }

    func delete(_ host: Host) {
        session(host.id).disconnect()
        sessions[host.id] = nil
        Secrets.delete(Secrets.passwordAccount(host))
        hosts.removeAll { $0.id == host.id }
        persist { try $0.delete(kind: "host", id: host.id) }
        for var other in hosts where other.jumpIDs.contains(host.id) {
            other.jumpIDs.removeAll { $0 == host.id }
            save(other)
        }
    }

    func touch(_ id: UUID) {
        guard var host = host(id) else { return }
        host.lastUsed = .now
        save(host)
    }

    /// Hôtes à traverser, rebonds compris, jusqu'à `id`.
    func chain(to id: UUID) throws -> [Host] {
        var path: [Host] = []
        var visiting: Set<UUID> = []
        func visit(_ id: UUID) throws {
            guard let host = host(id) else { throw SshError.Other(message: "Un rebond n'existe plus.") }
            guard visiting.insert(id).inserted else { throw SshError.Other(message: "Les rebonds de \(host.name) tournent en boucle.") }
            for jump in host.jumpIDs where !path.contains(where: { $0.id == jump }) { try visit(jump) }
            path.append(host)
            visiting.remove(id)
        }
        try visit(id)
        return path
    }

    func session(_ id: UUID) -> HostSession {
        if let session = sessions[id] { return session }
        let session = HostSession(hostID: id, store: self)
        sessions[id] = session
        return session
    }

    var activeSessions: [HostSession] { Array(sessions.values) }

    // MARK: Snippets

    func save(_ snippet: Snippet) {
        snippets.removeAll { $0.id == snippet.id }
        snippets.append(snippet)
        sort()
        persist { try $0.save(snippet, kind: "snippet", id: snippet.id) }
    }

    func delete(_ snippet: Snippet) {
        snippets.removeAll { $0.id == snippet.id }
        persist { try $0.delete(kind: "snippet", id: snippet.id) }
    }

    // MARK: Import

    /// Ajoute ou met à jour les hôtes de ~/.ssh/config. Groupe, tags et snippets restent.
    func merge(_ imported: [ImportedHost]) {
        for item in imported {
            var host = hosts.first { $0.sshAlias == item.alias } ?? Host(label: item.alias, sshAlias: item.alias)
            host.address = item.host
            host.port = item.port
            host.user = item.user
            host.keyPaths = item.keyPaths
            host.useAgent = !item.identitiesOnly
            host.agentSocket = item.agentSocket
            host.forwardAgent = item.forwardAgent
            host.proxyCommand = item.proxyCommand
            for spec in item.forwards where !host.tunnels.contains(where: { $0.spec == spec }) {
                host.tunnels.append(Tunnel(spec))
            }
            save(host)
        }
        // Les rebonds visent des alias : il faut que tous les hôtes existent.
        for item in imported where !item.jumps.isEmpty {
            guard var host = hosts.first(where: { $0.sshAlias == item.alias }) else { continue }
            host.jumpIDs = item.jumps.compactMap { jump in
                if let known = hosts.first(where: { $0.sshAlias == jump }) { return known.id }
                guard let parsed = Host.parse(jump) else { return nil }
                if let known = hosts.first(where: { $0.endpoint == parsed.endpoint }) { return known.id }
                save(parsed)
                return parsed.id
            }
            save(host)
        }
    }
}
