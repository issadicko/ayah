import Foundation
import LocalAuthentication
import Security

/// Mots de passe et phrases secrètes, dans le Trousseau de session.
@MainActor
enum Secrets {
    private static let service = "app.ayah.ssh"
    private static var unlockedUntil = Date.distantPast

    static func passwordAccount(_ host: Host) -> String { "password:\(host.id.uuidString)" }
    static func passphraseAccount(_ keyPath: String) -> String { "passphrase:\(keyPath)" }

    private static func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    static func exists(_ account: String) -> Bool {
        SecItemCopyMatching(query(account) as CFDictionary, nil) == errSecSuccess
    }

    /// Demande Touch ID si l'utilisateur l'a activé, puis lit le secret.
    /// Touch ID est ici une barrière de l'app : le Trousseau chiffre déjà les données.
    static func read(_ account: String) async -> String? {
        guard exists(account) else { return nil }
        if Preferences.shared.requireTouchID, unlockedUntil < .now {
            let allowed = try? await LAContext().evaluatePolicy(
                .deviceOwnerAuthentication, localizedReason: "utiliser vos mots de passe enregistrés"
            )
            guard allowed == true else { return nil }
            unlockedUntil = .now.addingTimeInterval(600)
        }
        return readWithoutPrompt(account)
    }

    static func readWithoutPrompt(_ account: String) -> String? {
        var item: CFTypeRef?
        var request = query(account)
        request[kSecReturnData] = true
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func modified(_ account: String) -> Date? {
        var item: CFTypeRef?
        var request = query(account)
        request[kSecReturnAttributes] = true
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess else { return nil }
        return (item as? [CFString: Any])?[kSecAttrModificationDate] as? Date
    }

    @discardableResult
    static func write(_ account: String, _ value: String) -> Bool {
        let data = [kSecValueData: Data(value.utf8)] as CFDictionary
        let status = SecItemUpdate(query(account) as CFDictionary, data)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        var item = query(account)
        item[kSecValueData] = Data(value.utf8)
        item[kSecAttrLabel] = "Ayah SSH"
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func delete(_ account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }
}
