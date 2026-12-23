import AyahCore
import Foundation

struct Host: Codable, Identifiable, Hashable {
    var id = UUID()
    var label = ""
    var address = ""
    var port: UInt16 = 22
    var user = NSUserName()
    var keyPaths: [String] = []
    var useAgent = true
    var agentSocket: String?
    var forwardAgent = false
    var proxyCommand: String?
    /// Rebonds, du premier au dernier.
    var jumpIDs: [UUID] = []
    var group = ""
    var tags: [String] = []
    var startupCommand = ""
    /// Garder les programmes en vie pendant une coupure. nil vaut oui : les hôtes déjà enregistrés n'ont pas ce champ.
    var persists: Bool?
    var tunnels: [Tunnel] = []
    /// Alias d'origine dans ~/.ssh/config : une nouvelle importation met à jour cet hôte.
    var sshAlias: String?
    var lastUsed: Date?

    var name: String { label.isEmpty ? address : label }
    var endpoint: String { "\(user)@\(address)" + (port == 22 ? "" : ":\(port)") }

    /// Un hôte qui lance déjà tmux ou screen garde sa propre commande.
    var keepsShell: Bool {
        let words = startupCommand.split { !$0.isLetter }
        return persists ?? true && !words.contains("tmux") && !words.contains("screen")
    }

    func matches(_ query: String) -> Bool {
        let haystack = ([label, address, user, group] + tags).joined(separator: " ")
        return query.split(separator: " ").allSatisfy {
            haystack.localizedStandardContains($0)
        }
    }

    /// Version à envoyer aux autres Macs : sans date locale, avec `~` à la place du dossier personnel.
    var portable: Host {
        var copy = self
        copy.lastUsed = nil
        copy.keyPaths = keyPaths.map { ($0 as NSString).abbreviatingWithTildeInPath }
        copy.agentSocket = agentSocket.map { ($0 as NSString).abbreviatingWithTildeInPath }
        return copy
    }

    var localized: Host {
        var copy = self
        copy.keyPaths = keyPaths.map { ($0 as NSString).expandingTildeInPath }
        copy.agentSocket = agentSocket.map { ($0 as NSString).expandingTildeInPath }
        return copy
    }

    /// Lit `user@hôte:port`. Renvoie nil si le texte ne ressemble pas à une adresse.
    static func parse(_ text: String) -> Host? {
        var rest = Substring(text.trimmingCharacters(in: .whitespaces))
        if rest.hasPrefix("ssh ") { rest = rest.dropFirst(4) }
        guard !rest.isEmpty, !rest.contains(where: \.isWhitespace), !rest.hasPrefix("-") else { return nil }
        var host = Host()
        if let at = rest.lastIndex(of: "@") {
            guard at > rest.startIndex else { return nil }
            host.user = String(rest[..<at])
            rest = rest[rest.index(after: at)...]
        }
        if rest.hasPrefix("["), let end = rest.firstIndex(of: "]") {
            let after = rest[rest.index(after: end)...]
            host.address = String(rest[rest.index(after: rest.startIndex)..<end])
            if after.hasPrefix(":") {
                guard let port = UInt16(after.dropFirst()) else { return nil }
                host.port = port
            }
        } else if rest.filter({ $0 == ":" }).count == 1, let colon = rest.firstIndex(of: ":") {
            guard let port = UInt16(rest[rest.index(after: colon)...]) else { return nil }
            host.port = port
            host.address = String(rest[..<colon])
        } else {
            host.address = String(rest)
        }
        return host.address.isEmpty || host.port == 0 ? nil : host
    }
}

struct Tunnel: Codable, Identifiable, Hashable {
    enum Kind: String, Codable, CaseIterable {
        case local, remote, socks
        var title: String {
            switch self {
            case .local: "Local"
            case .remote: "Distant"
            case .socks: "SOCKS"
            }
        }
    }

    var id = UUID()
    var name = ""
    var kind = Kind.local
    var bindHost = "127.0.0.1"
    var bindPort: UInt16 = 8080
    var targetHost = "127.0.0.1"
    var targetPort: UInt16 = 80
    /// Démarre dès que l'hôte est connecté.
    var autoStart = false

    var summary: String {
        switch kind {
        case .local: "Mac:\(bindPort) → \(targetHost):\(targetPort)"
        case .remote: "Serveur:\(bindPort) → \(targetHost):\(targetPort)"
        case .socks: "Proxy SOCKS5 sur \(bindHost):\(bindPort)"
        }
    }

    var spec: ForwardSpec {
        ForwardSpec(
            kind: kind == .local ? .local : kind == .remote ? .remote : .socks,
            bindHost: bindHost, bindPort: bindPort, targetHost: targetHost, targetPort: targetPort
        )
    }

    init() {}

    init(_ spec: ForwardSpec) {
        kind = spec.kind == .local ? .local : spec.kind == .remote ? .remote : .socks
        (bindHost, bindPort) = (spec.bindHost, spec.bindPort)
        (targetHost, targetPort) = (spec.targetHost, spec.targetPort)
    }
}

struct Snippet: Codable, Identifiable, Hashable {
    var id = UUID()
    var name = ""
    var command = ""
}

/// Session gardée ouverte sur un serveur. Propre à ce Mac : jamais synchronisée.
struct SavedShell: Codable, Identifiable, Hashable {
    var id = UUID()
    var hostID: UUID
    var name: String

    static func newName() -> String { "ayah-" + UUID().uuidString.prefix(8).lowercased() }
}
