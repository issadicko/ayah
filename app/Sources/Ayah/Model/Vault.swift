import CommonCrypto
import CryptoKit
import Foundation

/// Élément synchronisé. `json` vaut nil si l'élément a été supprimé.
struct SyncItem: Codable, Equatable {
    var kind: String
    var id: String
    var updated: Double
    var json: Data?
}

/// Fichier chiffré : AES-256-GCM, clé dérivée de la phrase secrète par PBKDF2-SHA256.
struct Vault: Codable {
    enum Failure: LocalizedError {
        case wrongPassphrase, unsupported
        var errorDescription: String? {
            switch self {
            case .wrongPassphrase: "La phrase secrète ne déchiffre pas ce fichier."
            case .unsupported: "Ce fichier vient d'une version plus récente d'Ayah."
            }
        }
    }

    private static let currentVersion = 1
    private static let iterations = 600_000
    private static let context = Data("ayah-sync-1".utf8)

    var version = Vault.currentVersion
    var salt: Data
    var iterations = Vault.iterations
    var box: Data

    static func newSalt() -> Data { Data((0..<16).map { _ in UInt8.random(in: 0...255) }) }

    static func seal(_ items: [SyncItem], passphrase: String, salt: Data) throws -> Vault {
        let key = derive(passphrase, salt, iterations)
        let box = try AES.GCM.seal(JSONEncoder().encode(items), using: key, authenticating: context)
        return Vault(salt: salt, box: box.combined!)
    }

    func open(passphrase: String) throws -> [SyncItem] {
        // Le fichier vient d'un dossier partagé : ses paramètres ne sont pas fiables.
        guard version == Self.currentVersion, (100_000...5_000_000).contains(iterations), salt.count == 16 else { throw Failure.unsupported }
        let key = Self.derive(passphrase, salt, iterations)
        guard let sealed = try? AES.GCM.SealedBox(combined: box),
              let plain = try? AES.GCM.open(sealed, using: key, authenticating: Self.context) else { throw Failure.wrongPassphrase }
        return try JSONDecoder().decode([SyncItem].self, from: plain)
    }

    private struct CacheKey: Hashable { let passphrase: String, salt: Data, iterations: Int }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [CacheKey: SymmetricKey] = [:]

    /// La dérivation prend environ 0,1 s. On la garde en mémoire pour la session.
    private static func derive(_ passphrase: String, _ salt: Data, _ iterations: Int) -> SymmetricKey {
        let id = CacheKey(passphrase: passphrase, salt: salt, iterations: iterations)
        if let key = lock.withLock({ cache[id] }) { return key }
        let password = Array(passphrase.precomposedStringWithCanonicalMapping.utf8).map(Int8.init(bitPattern:))
        var output = [UInt8](repeating: 0, count: 32)
        let status = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2), password, password.count, Array(salt), salt.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations), &output, output.count
        )
        precondition(status == kCCSuccess)
        let key = SymmetricKey(data: output)
        lock.withLock { cache[id] = key }
        return key
    }
}
