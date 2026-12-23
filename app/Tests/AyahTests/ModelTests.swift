@testable import Ayah
import AyahCore
import XCTest

@MainActor
final class ModelTests: XCTestCase {
    private var path = ""

    override func setUp() async throws {
        path = NSTemporaryDirectory() + UUID().uuidString + ".sqlite"
    }

    func testParsesTypedAddresses() {
        func check(_ text: String, _ endpoint: String?, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(Host.parse(text)?.endpoint, endpoint, file: file, line: line)
        }
        let me = NSUserName()
        check("root@10.0.0.1", "root@10.0.0.1")
        check("ssh deploy@web.fr:2222", "deploy@web.fr:2222")
        check("web", "\(me)@web")
        check("a@b@c", "a@b@c")
        check("root@[::1]:2200", "root@::1:2200")
        check("fe80::1", "\(me)@fe80::1")
        for bad in ["", "   ", "deux mots", "@web", "web:abc", "web:0", "web:99999", "-oProxyCommand=x"] { check(bad, nil) }
    }

    func testStoreSurvivesARestart() {
        let store = Store(path: path)
        var host = Host(label: "Prod", address: "10.0.0.1")
        host.tunnels = [Tunnel()]
        store.save(host)
        store.save(Snippet(name: "disque", command: "df -h"))
        host.label = "Production"
        store.save(host)

        let reopened = Store(path: path)
        XCTAssertEqual(reopened.hosts, [host])
        XCTAssertEqual(reopened.snippets.first?.command, "df -h")
        reopened.delete(host)
        XCTAssertTrue(Store(path: path).hosts.isEmpty)
    }

    func testUnreadableDatabaseIsNeverOverwritten() throws {
        try Data("pas une base".utf8 + Data(count: 4096)).write(to: URL(fileURLWithPath: path))
        let before = try Data(contentsOf: URL(fileURLWithPath: path))
        let store = Store(path: path)
        XCTAssertNotNil(store.saveError)
        store.save(Host(address: "x"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), before)
    }

    func testChainFollowsJumpsAndRejectsLoops() throws {
        let store = Store(path: path)
        var a = Host(address: "a"), b = Host(address: "b"), c = Host(address: "c")
        b.jumpIDs = [a.id]
        c.jumpIDs = [b.id]
        [a, b, c].forEach(store.save)
        XCTAssertEqual(try store.chain(to: c.id).map(\.address), ["a", "b", "c"])
        a.jumpIDs = [c.id]
        store.save(a)
        XCTAssertThrowsError(try store.chain(to: c.id))
    }

    func testImportUpdatesHostsWithoutLosingTheirGroup() {
        func item(_ alias: String, _ host: String, jumps: [String] = []) -> ImportedHost {
            ImportedHost(alias: alias, host: host, port: 22, user: "u", keyPaths: [], identitiesOnly: false, agentSocket: nil, forwardAgent: false,
                         jumps: jumps, proxyCommand: nil, forwards: [ForwardSpec(kind: .local, bindHost: "127.0.0.1", bindPort: 5432, targetHost: "127.0.0.1", targetPort: 5432)])
        }
        let store = Store(path: path)
        store.merge([item("db", "10.0.0.2", jumps: ["web", "root@bastion:2200"]), item("web", "10.0.0.1")])
        XCTAssertEqual(Set(store.hosts.map(\.address)), ["10.0.0.1", "10.0.0.2", "bastion"])
        var db = store.hosts.first { $0.sshAlias == "db" }!
        XCTAssertEqual(try store.chain(to: db.id).map(\.address), ["10.0.0.1", "bastion", "10.0.0.2"])
        db.group = "Prod"
        store.save(db)
        store.merge([item("db", "10.0.0.9", jumps: ["web", "root@bastion:2200"])])
        db = store.hosts.first { $0.sshAlias == "db" }!
        XCTAssertEqual([db.address, db.group], ["10.0.0.9", "Prod"])
        XCTAssertEqual([store.hosts.count, db.tunnels.count], [3, 1])
    }

    func testKeychainRoundTrip() async {
        let account = "test:\(UUID().uuidString)"
        defer { Secrets.delete(account) }
        XCTAssertTrue(Secrets.write(account, "un"))
        XCTAssertTrue(Secrets.write(account, "déux"))
        XCTAssertTrue(Secrets.exists(account))
        let value = await Secrets.read(account)
        XCTAssertEqual(value, "déux")
        Secrets.delete(account)
        XCTAssertFalse(Secrets.exists(account))
    }

    func testRecorderKeepsSplitCharactersWhole() throws {
        XCTAssertEqual(Recorder.completeLength(Data("aé".utf8)), 3)
        XCTAssertEqual(Recorder.completeLength(Data("aé".utf8).dropLast()), 1)
        XCTAssertEqual(Recorder.completeLength(Data("🙂".utf8).dropLast()), 0)
        let url = URL(fileURLWithPath: path + ".cast")
        let recorder = try Recorder(url: url, title: "t", columns: 80, rows: 24, screen: "")
        for byte in Data("é🙂\u{1b}[0m".utf8) { recorder.output(Data([byte])) }
        recorder.stop()
        XCTAssertEqual(try XCTUnwrap(Recording(url: url)).events().map(\.text).joined(), "é🙂\u{1b}[0m")
    }

    func testReplayShortensSilences() throws {
        let url = URL(fileURLWithPath: path + ".cast")
        try "{\"version\":2,\"width\":80,\"height\":24}\n[1.0,\"o\",\"a\"]\n[61.0,\"o\",\"b\"]\n[61.5,\"o\",\"c\"]\n[61.6,\"r\",\"120x20\"]\n[62.0,\"o\",\"cou".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(try XCTUnwrap(Recording(url: url)).events().map(\.time), [1, 3, 3.5])
        let grid = try XCTUnwrap(Recording(url: url)).largestGrid()
        XCTAssertEqual([grid.columns, grid.rows], [120, 24])
    }
}
