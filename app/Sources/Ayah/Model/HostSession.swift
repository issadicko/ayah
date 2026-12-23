import AyahCore
import Foundation

/// Question du moteur SSH, affichée dans le panneau qui se connecte.
enum Question {
    case hostKey(HostKeyInfo, reply: (Bool) -> Void)
    case prompt(AuthPrompt, reply: (_ answers: [String]?, _ save: Bool) -> Void)
}

/// Une connexion par hôte, partagée par ses terminaux, ses fichiers et ses tunnels.
/// Un deuxième onglet s'ouvre donc sans nouvelle authentification.
@MainActor @Observable
final class HostSession {
    enum State {
        case idle
        case connecting(String)
        case connected
        /// Connexion perdue : prochain essai à cette date.
        case waiting(attempt: Int, until: Date)
        case failed(SshError)
    }

    let hostID: UUID
    private(set) var state = State.idle
    private(set) var question: Question?
    /// Dernier aller-retour mesuré, en millisecondes.
    private(set) var latency: Double?
    private(set) var forwards: [UUID: Forward] = [:]
    private(set) var tunnelErrors: [UUID: String] = [:]

    /// Fichiers ouverts dans un éditeur.
    @ObservationIgnored private(set) lazy var edits = RemoteEdits(session: self)

    @ObservationIgnored private(set) var connection: Connection?
    @ObservationIgnored private var bridge: Bridge?
    @ObservationIgnored private var connecting: Task<Connection, Error>?
    @ObservationIgnored private var reconnecting: Task<Void, Never>?
    @ObservationIgnored private var pinger: Task<Void, Never>?
    /// Mots de passe saisis pendant cette session, pour reconnecter sans redemander.
    @ObservationIgnored private var typed: [String: String] = [:]
    @ObservationIgnored private var toSave: Set<String> = []
    @ObservationIgnored private var wantedTunnels: Set<UUID> = []
    /// Tunnels en cours d'ouverture : la connexion et l'utilisateur peuvent demander le même.
    @ObservationIgnored private var openingTunnels: Set<UUID> = []
    @ObservationIgnored private var listeners: [ObjectIdentifier: () -> Void] = [:]
    /// Raison pour laquelle ce serveur ne garde pas les sessions. nil tant que tout va bien.
    var missingPersistence: String?
    /// Commandes à finir avant de fermer la connexion.
    @ObservationIgnored private var farewells: [Task<Void, Never>] = []
    @ObservationIgnored private unowned let store: Store

    init(hostID: UUID, store: Store) {
        (self.hostID, self.store) = (hostID, store)
    }

    var isConnected: Bool { if case .connected = state { true } else { false } }
    var isConnecting: Bool { if case .connecting = state { true } else { false } }

    /// Prévient `owner` à chaque connexion rétablie.
    func onReconnect(_ owner: AnyObject, _ action: @escaping () -> Void) {
        listeners[ObjectIdentifier(owner)] = action
    }

    func removeListener(_ owner: AnyObject) {
        listeners[ObjectIdentifier(owner)] = nil
    }

    // MARK: Connexion

    func connect() async throws -> Connection {
        if let connection, !connection.isClosed() { return connection }
        if let connecting { return try await connecting.value }
        reconnecting?.cancel()
        let task = Task { try await open() }
        connecting = task
        defer { connecting = nil }
        return try await task.value
    }

    private func open() async throws -> Connection {
        state = .connecting("Préparation")
        // tmux a pu être installé depuis la dernière connexion.
        missingPersistence = nil
        let bridge = Bridge(self)
        self.bridge = bridge
        do {
            let chain = try store.chain(to: hostID)
            var specs: [HostSpec] = []
            for host in chain {
                let account = Secrets.passwordAccount(host)
                var password = typed[account]
                if password == nil { password = await Secrets.read(account) }
                specs.append(host.spec(password: password, enclaveKeys: host.keyPaths.compactMap(store.enclaveKey)))
            }
            let connection = try await AyahCore.connect(
                chain: specs, options: ConnectOptions(keepaliveSecs: 15, knownHostsPath: Preferences.knownHostsPath),
                delegate: bridge
            )
            guard self.bridge === bridge else {
                await connection.disconnect()
                throw SshError.Cancelled
            }
            self.connection = connection
            state = .connected
            for account in toSave { if let secret = typed[account] { Secrets.write(account, secret) } }
            toSave = []
            store.touch(hostID)
            startPinging(connection)
            startWantedTunnels()
            return connection
        } catch {
            if self.bridge === bridge {
                question = nil
                toSave = []
                let failure = error as? SshError ?? .Other(message: error.localizedDescription)
                // Un mot de passe refusé ne doit pas resservir au prochain essai.
                if case .AuthFailed = failure { typed = [:] }
                state = .failed(failure)
            }
            throw error
        }
    }

    func disconnect() {
        reconnecting?.cancel()
        pinger?.cancel()
        cancelQuestion()
        for forward in forwards.values { forward.stop() }
        forwards = [:]
        wantedTunnels = []
        typed = [:]
        bridge = nil
        latency = nil
        state = .idle
        if let connection {
            self.connection = nil
            let farewells = farewells
            self.farewells = []
            Task {
                for task in farewells { await task.value }
                await connection.disconnect()
            }
        }
    }

    /// Termine une session gardée sur le serveur.
    func endShell(_ name: String) {
        guard let connection else { return }
        farewells.append(Task { try? await connection.endPersistentShell(name: name) })
    }

    func rememberShell(_ name: String) { store.remember(name, on: hostID) }
    func forgetShell(_ name: String) { store.forget(name) }

    // MARK: Reprise

    private func lost() {
        guard connection != nil else { return }
        pinger?.cancel()
        for forward in forwards.values { forward.stop() }
        forwards = [:]
        connection = nil
        bridge = nil
        latency = nil
        guard Preferences.shared.autoReconnect, !listeners.isEmpty || !wantedTunnels.isEmpty || !edits.items.isEmpty else {
            state = .failed(.Closed)
            return
        }
        reconnect()
    }

    /// Réessaie après 0, 1, 2, 4, 8, 15 puis 30 s, jusqu'à ce que l'utilisateur arrête.
    private func reconnect() {
        reconnecting?.cancel()
        reconnecting = Task {
            let delays: [Double] = [0, 1, 2, 4, 8, 15, 30]
            for attempt in 0... {
                let delay = delays[min(attempt, delays.count - 1)]
                state = .waiting(attempt: attempt + 1, until: .now.addingTimeInterval(delay))
                try? await Task.sleep(for: .seconds(delay))
                // La Secure Enclave refuse de signer sur un Mac verrouillé : l'essai échouerait pour rien.
                while !Task.isCancelled, EnclaveKey.isScreenLocked, usesEnclave { try? await Task.sleep(for: .seconds(1)) }
                if Task.isCancelled { return }
                let task = Task { try await open() }
                connecting = task
                let result = await task.result
                connecting = nil
                if Task.isCancelled { return }
                switch result {
                case .success:
                    for listener in listeners.values { listener() }
                    return
                case .failure(let error):
                    // Seul un problème de réseau mérite un nouvel essai.
                    guard let error = error as? SshError, error.isTransient else { return }
                }
            }
        }
    }

    private var usesEnclave: Bool {
        ((try? store.chain(to: hostID)) ?? []).contains { $0.keyPaths.contains { EnclaveKey.id(from: $0) != nil } }
    }

    func reconnectNow() {
        if case .waiting = state { reconnect() }
    }

    func stopReconnecting() {
        reconnecting?.cancel()
        state = .failed(.Closed)
    }

    /// Après une veille, TCP peut rester muet 45 s avant de signaler la coupure.
    func checkAfterWake() {
        guard let connection else { return reconnectNow() }
        Task {
            let alive = await withTaskGroup(of: Bool.self) { group in
                group.addTask { (try? await connection.ping()) != nil }
                group.addTask { try? await Task.sleep(for: .seconds(4)); return false }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
            if !alive, self.connection === connection {
                lost()
                Task { await connection.disconnect() }
            }
        }
    }

    private func startPinging(_ connection: Connection) {
        pinger?.cancel()
        pinger = Task { [weak self] in
            while !Task.isCancelled {
                let micros = try? await connection.ping()
                guard let self, !Task.isCancelled else { return }
                self.latency = micros.map { Double($0) / 1000 }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    // MARK: Tunnels

    func startTunnel(_ tunnel: Tunnel) async {
        wantedTunnels.insert(tunnel.id)
        tunnelErrors[tunnel.id] = nil
        do {
            let connection = try await connect()
            guard forwards[tunnel.id] == nil, wantedTunnels.contains(tunnel.id),
                  openingTunnels.insert(tunnel.id).inserted else { return }
            defer { openingTunnels.remove(tunnel.id) }
            let forward = try await connection.startForward(spec: tunnel.spec)
            if wantedTunnels.contains(tunnel.id), self.connection === connection {
                forwards[tunnel.id] = forward
            } else {
                forward.stop()
            }
        } catch {
            wantedTunnels.remove(tunnel.id)
            tunnelErrors[tunnel.id] = error.text
        }
    }

    func stopTunnel(_ id: UUID) {
        wantedTunnels.remove(id)
        tunnelErrors[id] = nil
        forwards.removeValue(forKey: id)?.stop()
    }

    private func startWantedTunnels() {
        for tunnel in store.host(hostID)?.tunnels ?? [] where tunnel.autoStart || wantedTunnels.contains(tunnel.id) {
            Task { await startTunnel(tunnel) }
        }
    }

    // MARK: Questions

    fileprivate func ask(_ info: HostKeyInfo) async -> Bool {
        await withCheckedContinuation { continuation in
            question = .hostKey(info) { [weak self] accepted in
                self?.question = nil
                continuation.resume(returning: accepted)
            }
        }
    }

    fileprivate func ask(_ prompt: AuthPrompt) async -> [String]? {
        let account: String? = switch prompt.kind {
        case .password: (try? store.chain(to: hostID))?.first { $0.address == prompt.host && $0.user == prompt.user }.map(Secrets.passwordAccount)
        case .passphrase: prompt.keyPath.map(Secrets.passphraseAccount)
        case .challenge: nil
        }
        if prompt.kind == .passphrase, !prompt.retry, let account {
            if let known = typed[account] { return [known] }
            if let saved = await Secrets.read(account) { return [saved] }
        }
        return await withCheckedContinuation { continuation in
            question = .prompt(prompt) { [weak self] answers, save in
                self?.question = nil
                if let account, let secret = answers?.first {
                    self?.typed[account] = secret
                    if save { self?.toSave.insert(account) }
                }
                continuation.resume(returning: answers)
            }
        }
    }

    func cancelQuestion() {
        switch question {
        case .hostKey(_, let reply): reply(false)
        case .prompt(_, let reply): reply(nil, false)
        case nil: break
        }
    }

    /// Le moteur appelle ce pont depuis ses threads. Un pont remplacé n'a plus d'effet.
    private final class Bridge: ConnectionDelegate, @unchecked Sendable {
        private weak var session: HostSession?
        init(_ session: HostSession) { self.session = session }

        func confirmHostKey(info: HostKeyInfo) async -> Bool {
            guard let session = await current() else { return false }
            return await session.ask(info)
        }

        func prompt(prompt: AuthPrompt) async -> [String]? {
            guard let session = await current() else { return nil }
            return await session.ask(prompt)
        }

        func sign(keyId: String, data: Data) async -> Data? {
            guard let session = await current(), let key = await session.store.enclaveKey(keyId) else { return nil }
            return await key.sign(data)
        }

        func progress(message: String) {
            Task { @MainActor in
                if let session = self.current(), session.isConnecting { session.state = .connecting(message) }
            }
        }

        func disconnected(reason: String) {
            Task { @MainActor in self.current()?.lost() }
        }

        @MainActor private func current() -> HostSession? {
            session?.bridge === self ? session : nil
        }
    }
}

extension SshError {
    var isTransient: Bool {
        switch self {
        case .Unreachable, .Closed: true
        default: false
        }
    }

    /// UniFFI ne reprend pas les messages Rust : on les écrit ici.
    var text: String {
        switch self {
        case .Unreachable(let host, let message): "\(host) est injoignable : \(message)"
        case .HostKeyChanged(let host, _, let line, let fingerprint):
            "La clé de \(host) a changé. known_hosts en contient une autre, ligne \(line). Empreinte reçue : \(fingerprint)"
        case .HostKeyRejected(let host): "Vous avez refusé la clé de \(host)."
        case .AuthFailed(let host, let user, let methods):
            "\(host) refuse l'accès à \(user). Méthodes acceptées par le serveur : \(methods)."
        case .Cancelled: "Connexion annulée."
        case .Closed: "La connexion est fermée."
        case .Other(let message): message
        }
    }
}

extension Error {
    var text: String { (self as? SshError)?.text ?? localizedDescription }
}

extension Preferences {
    /// Les tests visent un autre fichier que `~/.ssh/known_hosts`.
    static var knownHostsPath: String? { ProcessInfo.processInfo.environment["AYAH_KNOWN_HOSTS"] }
}

extension Host {
    func spec(password: String?, enclaveKeys: [EnclaveKey] = []) -> HostSpec {
        HostSpec(
            host: address, port: port, user: user,
            appKeys: enclaveKeys.map { AppKey(id: $0.path, publicKey: $0.publicKey) },
            keyPaths: keyPaths.filter { EnclaveKey.id(from: $0) == nil }, password: password,
            useAgent: useAgent, agentSocket: agentSocket, forwardAgent: forwardAgent, proxyCommand: proxyCommand
        )
    }
}
