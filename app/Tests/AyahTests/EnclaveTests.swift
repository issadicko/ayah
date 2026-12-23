@testable import Ayah
import CryptoKit
import XCTest

@MainActor
final class EnclaveTests: XCTestCase {
    /// Sans Touch ID : la clé de test signe sans question.
    func testKeySurvivesARestartAndStaysOnThisMac() async throws {
        try XCTSkipUnless(EnclaveKey.isAvailable)
        try XCTSkipIf(EnclaveKey.isScreenLocked, "la puce refuse de créer une clé sur un Mac verrouillé")
        let path = NSTemporaryDirectory() + UUID().uuidString + ".sqlite"
        let store = Store(path: path)
        let key = try EnclaveKey(name: "essai", needsPresence: false)
        store.add(key)
        var host = Host(address: "10.0.0.1")
        host.keyPaths = ["/tmp/fichier", key.path]
        store.save(host)

        let again = Store(path: path)
        let loaded = try XCTUnwrap(again.enclaveKey(key.path))
        let data = Data("à signer".utf8)
        let signed = await loaded.sign(data)
        let signature = try XCTUnwrap(signed)
        XCTAssertEqual(signature.count, 64)
        let blob = Data(base64Encoded: String(key.publicKey.split(separator: " ")[1]))!
        let publicKey = try P256.Signing.PublicKey(x963Representation: blob.suffix(65))
        XCTAssertTrue(publicKey.isValidSignature(try P256.Signing.ECDSASignature(rawRepresentation: signature), for: data))

        // Le moteur reçoit la clé à part, et la synchronisation ne l'emporte pas.
        let spec = again.hosts[0].spec(password: nil, enclaveKeys: [loaded])
        XCTAssertEqual(spec.keyPaths, ["/tmp/fichier"])
        XCTAssertEqual(spec.appKeys.map(\.id), [key.path])
        XCTAssertFalse(again.exportItems(includingPasswords: true).contains { $0.kind == "enclave" })
        again.delete(loaded)
        XCTAssertEqual(again.hosts[0].keyPaths, ["/tmp/fichier"])
    }
}
