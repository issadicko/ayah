@testable import Ayah
import XCTest

/// Deux Macs simulés : deux bases et deux identifiants, un même dossier.
@MainActor
final class SyncTests: XCTestCase {
    private final class Mac {
        let store: Store, engine: SyncEngine
        private let suite = "ayah-test-\(UUID().uuidString)"
        @MainActor init(_ folder: URL, passphrase: String = "phrase assez longue") {
            store = Store(path: NSTemporaryDirectory() + suite + ".sqlite")
            engine = SyncEngine(store: store, defaults: UserDefaults(suiteName: suite)!)
            engine.enable(folder: folder, passphrase: passphrase, remember: false)
        }
        func clean() { UserDefaults.standard.removePersistentDomain(forName: suite) }
    }

    private var folder: URL!
    private var macs: [Mac] = []

    override func setUp() async throws {
        folder = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: UUID().uuidString)
    }

    override func tearDown() async throws {
        for mac in macs { mac.engine.disable(); mac.clean() }
        try? FileManager.default.removeItem(at: folder)
    }

    private func make(_ passphrase: String = "phrase assez longue") async -> Mac {
        let mac = Mac(folder, passphrase: passphrase)
        macs.append(mac)
        await settle(mac)
        return mac
    }

    /// `enable` lance déjà une passe : on attend qu'elle soit finie, puis on en refait une.
    private func settle(_ mac: Mac) async {
        for _ in 0..<400 where mac.engine.state == .off || mac.engine.state == .working { try? await Task.sleep(for: .milliseconds(10)) }
        await mac.engine.sync()
    }

    func testChangesAndDeletionsReachTheOtherMac() async throws {
        let a = await make(), b = await make()
        var host = Host(label: "Prod", address: "10.0.0.1")
        host.keyPaths = [NSHomeDirectory() + "/.ssh/id_ed25519"]
        a.store.save(host)
        a.store.save(Snippet(name: "disque", command: "df -h"))
        await a.engine.sync()
        await b.engine.sync()
        XCTAssertEqual(b.store.hosts, [host])
        XCTAssertEqual(b.store.snippets.map(\.command), ["df -h"])
        XCTAssertEqual(b.engine.otherMacs, 1)

        // Rien n'est lisible dans le dossier.
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            XCTAssertNil(try Data(contentsOf: file).range(of: Data("10.0.0.1".utf8)))
        }

        b.store.delete(host)
        await b.engine.sync()
        await a.engine.sync()
        XCTAssertTrue(a.store.hosts.isEmpty)
        // La suppression tient : l'ancien fichier de A ne ressuscite pas l'hôte.
        await b.engine.sync()
        XCTAssertTrue(b.store.hosts.isEmpty)
    }

    func testConnectingDoesNotOverwriteAnEditFromAnotherMac() async throws {
        let a = await make(), b = await make()
        var host = Host(label: "Prod", address: "10.0.0.1")
        a.store.save(host)
        await a.engine.sync()
        await b.engine.sync()
        host.label = "Production"
        b.store.save(host)
        a.store.touch(host.id)
        await a.engine.sync()
        await b.engine.sync()
        await a.engine.sync()
        XCTAssertEqual(b.store.hosts.first?.label, "Production")
        XCTAssertEqual(a.store.hosts.first?.label, "Production")
        XCTAssertNotNil(a.store.hosts.first?.lastUsed)
        XCTAssertNil(b.store.hosts.first?.lastUsed)
    }

    func testWrongPassphraseIsReportedAndLosesNothing() async throws {
        let a = await make()
        a.store.save(Host(address: "10.0.0.1"))
        await a.engine.sync()
        let b = await make("une autre phrase longue")
        guard case .failed(let message) = b.engine.state else { return XCTFail("\(b.engine.state)") }
        XCTAssertTrue(message.contains("phrase secrète"), message)
        XCTAssertTrue(b.store.hosts.isEmpty)
        await a.engine.sync()
        XCTAssertEqual(a.store.hosts.count, 1)
    }

    func testVaultRejectsATamperedFile() throws {
        let items = [SyncItem(kind: "host", id: "x", updated: 1, json: Data("{}".utf8))]
        var vault = try Vault.seal(items, passphrase: "phrase", salt: Vault.newSalt())
        XCTAssertEqual(try vault.open(passphrase: "phrase"), items)
        XCTAssertThrowsError(try vault.open(passphrase: "Phrase"))
        vault.box[20] ^= 1
        XCTAssertThrowsError(try vault.open(passphrase: "phrase"))
        vault.iterations = 1
        XCTAssertThrowsError(try vault.open(passphrase: "phrase"))
    }

    /// Les deux Macs simulés partagent le vrai Trousseau : on vérifie l'export et la fusion, pas le transport.
    func testPasswordsAreExportedOnlyWhenAsked() async throws {
        let store = Store(path: NSTemporaryDirectory() + UUID().uuidString + ".sqlite")
        let host = Host(address: "10.0.0.1")
        store.save(host)
        let account = Secrets.passwordAccount(host)
        defer { Secrets.delete(account) }
        Secrets.write(account, "ancien")
        XCTAssertFalse(store.exportItems(includingPasswords: false).contains { $0.kind == "password" })
        XCTAssertEqual(store.exportItems(includingPasswords: true).first { $0.kind == "password" }?.json, Data("ancien".utf8))

        let stale = SyncItem(kind: "password", id: account, updated: Date.now.timeIntervalSince1970 - 3600, json: Data("périmé".utf8))
        store.apply([stale], includingPasswords: true)
        XCTAssertEqual(Secrets.readWithoutPrompt(account), "ancien")
        let fresh = SyncItem(kind: "password", id: account, updated: Date.now.timeIntervalSince1970 + 60, json: Data("neuf".utf8))
        store.apply([fresh], includingPasswords: false)
        XCTAssertEqual(Secrets.readWithoutPrompt(account), "ancien")
        store.apply([fresh], includingPasswords: true)
        XCTAssertEqual(Secrets.readWithoutPrompt(account), "neuf")
        // Le mot de passe reçu garde la date de l'autre Mac.
        XCTAssertEqual(store.exportItems(includingPasswords: true).first { $0.kind == "password" }?.updated, fresh.updated)
        // Un identifiant forgé ne peut pas viser un autre secret de l'app.
        store.apply([SyncItem(kind: "password", id: "anthropic", updated: 9e9, json: Data("x".utf8))], includingPasswords: true)
        XCTAssertNotEqual(Secrets.readWithoutPrompt("anthropic"), "x")
    }
}
