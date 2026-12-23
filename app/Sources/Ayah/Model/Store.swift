import AyahCore
import Foundation

@MainActor @Observable
final class Store {
    private(set) var hosts: [Host] = []
    private(set) var snippets: [Snippet] = []
    /// Sessions distantes que ce Mac peut reprendre.
    private(set) var shells: [SavedShell] = []
    /// Clés de la Secure Enclave. Elles ne marchent que sur ce Mac : jamais synchronisées.
    private(set) var enclaveKeys: [EnclaveKey] = []
    /// Erreur d'enregistrement à montrer à l'utilisateur.
    var saveError: String?
    /// Appelé après chaque modification à synchroniser.
    @ObservationIgnored var onChange: (() -> Void)?

    @ObservationIgnored private var sessions: [UUID: HostSession] = [:]
    @ObservationIgnored private let database: Database?

    init(path: String? = nil) {
        var opened: Database?
        do {
            let database = try Database(path: path ?? ProcessInfo.processInfo.environment["AYAH_DB"] ?? Database.defaultPath())
            hosts = try database.load(Host.self, kind: "host")
            snippets = try database.load(Snippet.self, kind: "snippet")
            shells = try database.load(SavedShell.self, kind: "shell")
            enclaveKeys = try database.load(EnclaveKey.self, kind: "enclave")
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
        do { try action(database); onChange?() } catch { saveError = error.localizedDescription }
    }

    /// Écrit sans déclencher la synchronisation.
    private func persistLocally(_ action: (Database) throws -> Void) {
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
        forgetPassword(host)
        for shell in shells where shell.hostID == host.id { forget(shell.name) }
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
        hosts = hosts.map { $0.id == id ? host : $0 }
        // Sans nouvelle date : se connecter ici ne doit pas effacer une modification faite ailleurs.
        persist { try $0.save(host, kind: "host", id: id, updated: nil) }
    }

    /// Oublie le mot de passe ici et, si la synchronisation les inclut, sur les autres Macs.
    func forgetPassword(_ host: Host) {
        let account = Secrets.passwordAccount(host)
        guard Secrets.exists(account) else { return }
        Secrets.delete(account)
        persist { try $0.mark(kind: "password", id: account, updated: Date().timeIntervalSince1970, deleted: true) }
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

    // MARK: Sessions distantes

    func remember(_ name: String, on hostID: UUID) {
        guard !shells.contains(where: { $0.name == name }) else { return }
        let shell = SavedShell(hostID: hostID, name: name)
        shells.append(shell)
        persistLocally { try $0.save(shell, kind: "shell", id: shell.id) }
    }

    func forget(_ name: String) {
        for shell in shells where shell.name == name { persistLocally { try $0.remove(kind: "shell", id: shell.id) } }
        shells.removeAll { $0.name == name }
    }

    // MARK: Clés de la Secure Enclave

    func add(_ key: EnclaveKey) {
        enclaveKeys.append(key)
        persistLocally { try $0.save(key, kind: "enclave", id: key.id) }
    }

    func delete(_ key: EnclaveKey) {
        enclaveKeys.removeAll { $0.id == key.id }
        persistLocally { try $0.remove(kind: "enclave", id: key.id) }
        for var host in hosts where host.keyPaths.contains(key.path) {
            host.keyPaths.removeAll { $0 == key.path }
            save(host)
        }
    }

    func enclaveKey(_ path: String) -> EnclaveKey? {
        EnclaveKey.id(from: path).flatMap { id in enclaveKeys.first { $0.id == id } }
    }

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

    // MARK: Synchronisation

    func exportItems(includingPasswords: Bool) -> [SyncItem] {
        guard let database, let dates = try? database.dates(), let marks = try? database.marks() else { return [] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        func item(_ kind: String, _ id: UUID, _ value: some Encodable) -> SyncItem? {
            guard let updated = dates["\(kind)/\(id.uuidString)"], let json = try? encoder.encode(value) else { return nil }
            return SyncItem(kind: kind, id: id.uuidString, updated: updated, json: json)
        }
        var items = hosts.compactMap { item("host", $0.id, $0.portable) } + snippets.compactMap { item("snippet", $0.id, $0) }
        items += marks.filter { $0.deleted && ($0.kind != "password" || includingPasswords) }.map { SyncItem(kind: $0.kind, id: $0.id, updated: $0.updated) }
        guard includingPasswords else { return items.sorted { $0.id < $1.id } }
        for host in hosts {
            let account = Secrets.passwordAccount(host)
            guard let date = passwordDate(account, marks), let password = Secrets.readWithoutPrompt(account) else { continue }
            items.append(SyncItem(kind: "password", id: account, updated: date, json: Data(password.utf8)))
        }
        return items.sorted { ($0.id, $0.kind) < ($1.id, $1.kind) }
    }

    /// Date de saisie d'un mot de passe. Un mot de passe reçu garde la date de l'autre Mac.
    private func passwordDate(_ account: String, _ marks: [Database.Mark]) -> Double? {
        guard let modified = Secrets.modified(account)?.timeIntervalSince1970 else { return nil }
        guard let mark = marks.first(where: { $0.kind == "password" && $0.id == account && !$0.deleted }),
              let received = marks.first(where: { $0.kind == "received" && $0.id == account }),
              modified <= received.updated + 1 else { return modified }
        return mark.updated
    }

    /// Fusionne les éléments d'autres Macs. Le plus récent gagne.
    func apply(_ items: [SyncItem], includingPasswords: Bool) {
        guard let database, let dates = try? database.dates(), let marks = try? database.marks() else { return }
        var newest: [String: SyncItem] = [:]
        for item in items where item.updated > newest["\(item.kind)/\(item.id)"]?.updated ?? 0 { newest["\(item.kind)/\(item.id)"] = item }
        let deleted = Dictionary(marks.filter(\.deleted).map { ("\($0.kind)/\($0.id)", $0.updated) }, uniquingKeysWith: max)
        let listener = onChange
        onChange = nil
        defer { onChange = listener; sort() }
        for (key, item) in newest where item.updated > max(dates[key] ?? 0, deleted[key] ?? 0) {
            let id = UUID(uuidString: item.id)
            switch (item.kind, item.json) {
            case ("host", let json?):
                guard let id, var host = try? JSONDecoder().decode(Host.self, from: json), host.id == id else { continue }
                host = host.localized
                host.lastUsed = self.host(id)?.lastUsed
                hosts.removeAll { $0.id == id }
                hosts.append(host)
                persist { try $0.save(host, kind: "host", id: id, updated: item.updated) }
            case ("snippet", let json?):
                guard let id, let snippet = try? JSONDecoder().decode(Snippet.self, from: json), snippet.id == id else { continue }
                snippets.removeAll { $0.id == id }
                snippets.append(snippet)
                persist { try $0.save(snippet, kind: "snippet", id: id, updated: item.updated) }
            case ("host", nil):
                guard let id else { continue }
                sessions[id]?.disconnect()
                sessions[id] = nil
                hosts.removeAll { $0.id == id }
                persist { try $0.delete(kind: "host", id: id, updated: item.updated) }
            case ("snippet", nil):
                guard let id else { continue }
                snippets.removeAll { $0.id == id }
                persist { try $0.delete(kind: "snippet", id: id, updated: item.updated) }
            case ("password", let json):
                guard includingPasswords, item.id.hasPrefix("password:"), item.updated > passwordDate(item.id, marks) ?? 0 else { continue }
                if let json {
                    Secrets.write(item.id, String(decoding: json, as: UTF8.self))
                    persist {
                        try $0.mark(kind: "password", id: item.id, updated: item.updated, deleted: false)
                        try $0.mark(kind: "received", id: item.id, updated: Date().timeIntervalSince1970, deleted: false)
                    }
                } else {
                    Secrets.delete(item.id)
                    persist { try $0.mark(kind: "password", id: item.id, updated: item.updated, deleted: true) }
                }
            default: continue
            }
        }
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
