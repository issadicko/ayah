@testable import Ayah
import Network
import XCTest

/// Un faux serveur HTTP local remplace l'API : aucun appel ne sort du Mac.
@MainActor
final class AssistantTests: XCTestCase {
    private final class Server: @unchecked Sendable {
        let listener: NWListener
        private let lock = NSLock()
        private var bodies: [Data] = []
        private var replies: [String]
        var requests: [[String: Any]] { lock.withLock { bodies.map { try! JSONSerialization.jsonObject(with: $0) as! [String: Any] } } }

        init(_ replies: [String]) async throws {
            self.replies = replies
            listener = try NWListener(using: .tcp, on: .any)
            listener.newConnectionHandler = { [weak self] connection in
                connection.start(queue: .global())
                self?.read(connection, Data())
            }
            await withCheckedContinuation { continuation in
                listener.stateUpdateHandler = { if case .ready = $0 { continuation.resume() } }
                listener.start(queue: .global())
            }
        }

        private func read(_ connection: NWConnection, _ buffer: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [self] data, _, _, _ in
                let buffer = buffer + (data ?? Data())
                if let split = buffer.range(of: Data("\r\n\r\n".utf8)) {
                    let head = String(decoding: buffer[..<split.lowerBound], as: UTF8.self).lowercased()
                    let length = head.components(separatedBy: "content-length: ").last.flatMap { Int($0.prefix { $0.isNumber }) } ?? 0
                    let body = buffer[split.upperBound...]
                    if body.count >= length {
                        let reply = lock.withLock { bodies.append(Data(body)); return replies.removeFirst() }
                        return connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
                    }
                }
                read(connection, buffer)
            }
        }
    }

    private static func stream(_ events: [String]) -> String {
        "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n" + events.map { "event: x\ndata: \($0)\n\n" }.joined()
    }

    private static let answer = stream([
        #"{"type":"message_start","message":{"id":"m"}}"#,
        #"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#,
        #"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"SIG"}}"#,
        #"{"type":"content_block_stop","index":0}"#,
        #"{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"#,
        #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Voyez "}}"#,
        #"{"type":"ping"}"#,
        #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"l'été"}}"#,
        #"{"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#,
        #"{"type":"message_stop"}"#,
    ])

    private var server: Server!

    private func start(_ replies: [String]) async throws {
        server = try await Server(replies)
        setenv("AYAH_CLAUDE_URL", "http://127.0.0.1:\(server.listener.port!.rawValue)/v1/messages", 1)
    }

    override func tearDown() async throws {
        server?.listener.cancel()
        unsetenv("AYAH_CLAUDE_URL")
    }

    private func send(_ messages: [[String: Any]]) async throws -> (blocks: [[String: Any]], text: String) {
        var text = ""
        let blocks = try await ClaudeClient.send(key: "test", model: "claude-opus-5-6", system: "s", messages: messages) { text += $0 }
        return (blocks, text)
    }

    func testStreamsTextAndKeepsThinkingForTheNextTurn() async throws {
        try await start([Self.answer])
        let result = try await send([["role": "user", "content": "q"]])
        XCTAssertEqual(result.text, "Voyez l'été")
        XCTAssertEqual(result.blocks.map { $0["type"] as? String }, ["thinking", "text"])
        XCTAssertEqual(result.blocks[0]["signature"] as? String, "SIG")
        XCTAssertEqual(result.blocks[1]["text"] as? String, "Voyez l'été")
        let request = server.requests[0]
        XCTAssertEqual(request["model"] as? String, "claude-opus-5-6")
        XCTAssertEqual(request["fallbacks"] as? String, "default")
    }

    func testErrorsAreExplained() async throws {
        let refused = Self.stream([#"{"type":"message_delta","delta":{"stop_reason":"refusal"}}"#])
        let cut = Self.stream([#"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#])
        let body = #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#
        try await start(["HTTP/1.1 401 Unauthorized\r\ncontent-length: \(body.utf8.count)\r\nconnection: close\r\n\r\n\(body)", refused, cut])
        for expected in ["clé API", "refusé", "interrompue"] {
            do {
                _ = try await send([["role": "user", "content": "q"]])
                XCTFail("erreur attendue : \(expected)")
            } catch { XCTAssertTrue(error.localizedDescription.contains(expected), error.localizedDescription) }
        }
    }

    func testAnswerSplitsCommandsFromText() {
        XCTAssertEqual(Answer.parts("Faites :\n\n```bash\ndf -h\n```\nPuis\n```\nls\n"), [.prose("Faites :"), .code("df -h"), .prose("Puis"), .code("ls")])
    }

    func testThinkingBeforeAModelSwitchIsNotReplayed() {
        let blocks: [[String: Any]] = [["type": "thinking", "signature": "A"], ["type": "text", "text": "début"], ["type": "fallback"], ["type": "thinking", "signature": "B"], ["type": "text", "text": "fin"]]
        XCTAssertEqual(ClaudeClient.replayable(blocks).map { $0["type"] as? String }, ["text", "fallback", "thinking", "text"])
    }
}
