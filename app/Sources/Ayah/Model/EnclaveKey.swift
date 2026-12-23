import AyahCore
import CoreGraphics
import CryptoKit
import Foundation
import LocalAuthentication

/// Clé SSH créée dans la Secure Enclave. Sa partie privée ne sort jamais de la puce.
///
/// `blob` est chiffré par la puce : copié sur un autre Mac, il ne sert à rien.
struct EnclaveKey: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var blob: Data
    /// Demande Touch ID ou le mot de passe du Mac avant de signer.
    var needsPresence: Bool
    var publicKey: String

    static var isScreenLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    static var isAvailable: Bool { SecureEnclave.isAvailable }
    private static let prefix = "enclave:"

    /// Forme utilisée dans `Host.keyPaths`, à côté des chemins de fichiers.
    var path: String { Self.prefix + id.uuidString }

    static func id(from path: String) -> UUID? {
        path.hasPrefix(prefix) ? UUID(uuidString: String(path.dropFirst(prefix.count))) : nil
    }

    var fingerprint: String {
        let blob = Data(base64Encoded: String(publicKey.split(separator: " ")[1])) ?? Data()
        return "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString().trimmingCharacters(in: ["="])
    }

    init(name: String, needsPresence: Bool) throws {
        var error: Unmanaged<CFError>?
        let flags: SecAccessControlCreateFlags = needsPresence ? [.privateKeyUsage, .userPresence] : .privateKeyUsage
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, &error) else {
            throw error!.takeRetainedValue()
        }
        let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
        (self.name, self.needsPresence, blob) = (name, needsPresence, key.dataRepresentation)
        publicKey = Self.openSSH(key.publicKey, comment: name)
    }

    /// Ligne `ecdsa-sha2-nistp256 …`, à placer dans `authorized_keys`.
    static func openSSH(_ key: P256.Signing.PublicKey, comment: String) -> String {
        var wire = Data()
        for part in [Data("ecdsa-sha2-nistp256".utf8), Data("nistp256".utf8), key.x963Representation] {
            withUnsafeBytes(of: UInt32(part.count).bigEndian) { wire.append(contentsOf: $0) }
            wire.append(part)
        }
        let comment = comment.components(separatedBy: .newlines).joined(separator: " ")
        return "ecdsa-sha2-nistp256 \(wire.base64EncodedString()) \(comment)"
    }

    /// Un accord Touch ID vaut 10 minutes : une reconnexion ne redemande pas le doigt.
    @MainActor private static var unlocked: [UUID: (context: LAContext, until: Date)] = [:]

    @MainActor func sign(_ data: Data) async -> Data? {
        let known = Self.unlocked[id].flatMap { $0.until > .now ? $0.context : nil }
        let context = known ?? LAContext()
        context.localizedReason = "utiliser la clé SSH « \(name) »"
        let blob = blob
        // La signature bloque pendant la question Touch ID : pas sur le thread de l'interface.
        let signature = await Task.detached { () -> Data? in
            let key = try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob, authenticationContext: context)
            return try? key?.signature(for: data).rawRepresentation
        }.value
        if signature == nil { Self.unlocked[id] = nil } else if known == nil { Self.unlocked[id] = (context, .now.addingTimeInterval(600)) }
        return signature
    }
}
