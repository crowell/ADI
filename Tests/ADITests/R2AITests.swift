import Foundation
import XCTest
@testable import ADI

final class R2AITests: XCTestCase {
    func testPluginDiscoveryAndDirectDecompilation() throws {
        let found = DecompilerBackend.discover(["decai"]) { command in
            command == "r2ai -h" ? "Usage: r2ai\n| r2ai -d   Decompile" : ""
        }
        XCTAssertEqual(found, [.pdc, .r2ai, .decai])
        XCTAssertEqual(DecompilerBackend.discover([]) { _ in "" }, [.pdc])
        for backend in [DecompilerBackend.r2ai, .decai] {
            XCTAssertFalse(backend.supportsEditing)
            XCTAssertTrue(backend.isAI)
            let name = backend == .r2ai ? "r2ai" : "decai"
            for route in [true, false] {
                XCTAssertEqual(backend.request("", at: 301, canRoute: route), "\(name) -d @ 301")
            }
            let fence = "```"
            let code = try R2AI.code("\(fence)c\r\nint f() {}\r\n\(fence)\n", backend: backend)
            XCTAssertEqual(code.code, "int f() {}")
            XCTAssertThrowsError(try R2AI.code("ERROR: no model", backend: backend))
        }
    }

    func testLiteralPromptAndContinuation() throws {
        let prompt = "-h; s 1 @ 2\n\"hello\" | \u{0}foo\\"
        let first = AIRequest(prompt: prompt, address: 32, attachFunction: true, tools: false, previous: nil)
        XCTAssertEqual(try first.command(), "\"r2ai -d Question: -h; s 1 @ 2 \\\"hello\\\" |  foo\\ \" @ 32")
        let follow = AIRequest(prompt: prompt, address: 33, attachFunction: false, tools: false, previous: 15)
        XCTAssertEqual(try follow.command(), "r2ai -sc 15 " + Data(prompt.utf8).base64EncodedString())
        let huge = AIRequest(prompt: String(repeating: "ñ", count: 2200), address: 0,
                            attachFunction: false, tools: false, previous: nil)
        XCTAssertThrowsError(try huge.command())
    }

    func testToolReviewIsBoundToOneReadOnlyRequest() throws {
        var sent = [String]()
        let plugin = R2AI { command in
            sent.append(command)
            if command == "r2ai -sj" {
                return #"""
                    {"tasks":[{"id":2,"state":"complete","output":"log","response":"answer"},
                    {"id":5,"state":"wait-approve","pending_tool_sequence":7,"pending_tool":"r2cmd",
                     "pending_tool_args":"{\"command\":\"pd 3 @ 0x100\"}"}]}
                    """#
            }
            return command.hasPrefix("r2ai -sy") ? "Approved task 5" : "Declined task 5"
        }
        let tasks = try plugin.tasks()
        XCTAssertEqual(tasks.first?.result, "answer")
        let waiting = try XCTUnwrap(tasks.last)
        XCTAssertEqual(waiting.reviewCommand, "pd 3 @ 0x100")
        try plugin.answer(waiting, approve: true, at: 512)
        XCTAssertEqual(sent.last, "r2ai -sy 5 7 @ 512")
        for args in [#"{"command":"pd 3; s 2"}"#, #"{"command":"pd 0"}"#, #"{"command":"px 99999"}"#,
                     #"{"command":"pdf @ abc"}"#, #"{"command":"s 4","command":"i"}"#, #"{"command":"q"}"#] {
            let bad = AITask(id: 5, state: "wait-approve", response: nil, output: nil, error: nil,
                             pendingTool: "r2cmd", pendingToolArgs: args, pendingToolSequence: 8)
            XCTAssertNil(bad.reviewCommand)
            XCTAssertThrowsError(try plugin.answer(bad, approve: true, at: 555))
            try plugin.answer(bad, approve: false, at: 555)
            XCTAssertEqual(sent.last, "r2ai -sn 5 8 @ 555")
        }
        XCTAssertEqual(sent.filter { $0.hasPrefix("r2ai -sy") }.count, 1)
    }

    func testPrivateProviderKeyUpdate() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent(".config/r2ai/apikeys.txt")
        try AIKeyFile.save("initial", for: "openai", home: home)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "openai=initial\n")
        try "# keys\nOpenAI_API_KEY=old\nother=keep\nopenai=duplicate\n".write(to: file, atomically: true, encoding: .utf8)
        try AIKeyFile.save("example==", for: "openai", home: home)
        XCTAssertThrowsError(try AIKeyFile.save("bad\nother=changed", for: "openai", home: home))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "openai=example==\n# keys\nother=keep\n")
        #if !os(Windows)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        #endif
        XCTAssertThrowsError(try AIConnection(provider: "acp", agent: "bad\nline").validate())
        XCTAssertThrowsError(try AIConnection(provider: "openai", baseURL: "https://u:pw@test.invalid").validate())
    }

    @MainActor
    func testTabsKeepDraftsAndCloseIndependently() async {
        let chat = AIChat()
        let first = chat.current
        first.draft = "first"
        chat.addTab()
        let second = chat.current
        second.draft = "second"
        chat.close(first)
        XCTAssertTrue(chat.current === second)
        XCTAssertEqual(chat.current.draft, "second")
        chat.close(second)
        XCTAssertEqual(chat.tabs.count, 1)
        XCTAssertTrue(chat.current.draft.isEmpty)
    }

    #if os(macOS)
    // The test agent speaks ACP over stdio and only contacts the loopback MCP
    // endpoint supplied by r2ai. It never uses a model, provider or key.
    @MainActor
    func testParallelACPChatsInLiveSession() async throws {
        let model = Workspace()
        defer { model.closeFile() }
        let binary = URL(fileURLWithPath: "/bin/echo")
        let info = try await model.engine.open(binary)
        guard info.decompilers.contains(.r2ai) else { throw XCTSkip("Install r2ai to exercise ACP.") }
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("ADI Agent \(UUID()).py")
        defer { try? FileManager.default.removeItem(at: script) }
        try Self.agent.write(to: script, atomically: true, encoding: .utf8)
        model.info = info
        model.binary = binary
        model.database = try Database(binary: binary)
        model.address = info.entry
        model.enableAI()
        await model.ai.setup?.value
        let chat = model.ai
        XCTAssertTrue(chat.enabled, chat.setupError)
        let settings = try XCTUnwrap(chat.settings)
        XCTAssertTrue(settings.supportsTools)
        try await chat.configure(AIConnection(provider: "acp", agent: "/usr/bin/python3 \"\(script.path)\""), key: "")
        let first = chat.current
        first.draft = "first"
        first.attachFunction = true
        chat.send(at: info.entry, function: model.function, info: info)
        chat.addTab()
        let second = chat.current
        second.draft = "second"
        chat.send(at: info.entry, function: model.function, info: info)
        try await waitUntil { (first.pending != nil && second.pending != nil) || !first.busy || !second.busy }
        let approve = try XCTUnwrap(first.pending, first.messages.last?.text ?? "")
        let deny = try XCTUnwrap(second.pending, second.messages.last?.text ?? "")
        XCTAssertNotEqual(approve.id, deny.id)
        let listing = try await model.engine.query("pd 1", at: info.entry)
        XCTAssertFalse(listing.isEmpty)
        chat.review(deny, in: second, approve: false)
        chat.review(approve, in: first, approve: true)
        try await waitUntil { !first.busy && !second.busy }
        XCTAssertTrue(first.messages.last?.text.contains("turn 1 approved") == true, first.messages.last?.text ?? "")
        XCTAssertEqual(second.messages.last?.text, "turn 1 declined")
        let agent = try XCTUnwrap(first.connection)
        try await chat.configure(AIConnection(provider: "openapi", model: "test", baseURL: "http://127.0.0.1:1"), key: "")
        XCTAssertNil(chat.current.connection)
        XCTAssertEqual(chat.settings?.connection.provider, "openapi")
        chat.current = first
        first.draft = "follow up"
        chat.send(at: info.entry, function: model.function, info: info)
        try await waitUntil { !first.busy }
        XCTAssertEqual(first.messages.last?.text, "turn 2 continued")
        try await chat.configure(agent, key: "")
        chat.addTab()
        let cancelled = chat.current
        cancelled.draft = "pause for approval"
        chat.send(at: info.entry, function: model.function, info: info)
        try await waitUntil { cancelled.pending != nil || !cancelled.busy }
        XCTAssertNotNil(cancelled.pending)
        chat.stop(cancelled)
        XCTAssertFalse(cancelled.busy)
        XCTAssertNil(cancelled.pending)
        let result = try await model.engine.decompile(at: info.entry, using: .r2ai)
        XCTAssertEqual(result.code, "int sample(void) { return 7; }")
        chat.close(first)
        chat.close(second)
        try await waitUntil { (try await model.engine.aiTasks()).isEmpty }
    }

    @MainActor private func waitUntil(_ ready: () async throws -> Bool) async throws {
        for _ in 0..<150 {
            if try await ready() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw TypeIssue("Timed out waiting for the local r2ai test agent.")
    }

    private static let agent = #"""
    import json, sys, http.client, urllib.parse
    def send(**params):
        print(json.dumps(dict(jsonrpc="2.0", **params)), flush=True)
    turn = 0
    for line in sys.stdin:
        msg = json.loads(line)
        params = msg["params"]
        if msg["method"] == "initialize":
            result = {"protocolVersion": 1, "agentCapabilities": {"mcpCapabilities": {"http": True}}}
        elif msg["method"] == "session/new":
            servers = params["mcpServers"]
            result = {"sessionId": "fixture"}
        elif msg["method"] == "session/prompt":
            turn += 1
            text = params["prompt"][0]["text"]
            if "Question:" in text and "first" in text:
                assert "[BEGIN]" in text
            if not servers:
                answer = "int sample(void) { return 7; }"
            elif turn == 1:
                server = servers[0]
                url = urllib.parse.urlsplit(server["url"])
                assert url.hostname == "127.0.0.1"
                headers = {h["name"]: h["value"] for h in server["headers"]}
                headers["Content-Type"] = "application/json"
                conn = http.client.HTTPConnection(url.hostname, url.port, timeout=15)
                call = {"name":"r2cmd", "arguments":{"command":"pd 1"}}
                body = dict(jsonrpc="2.0", id=1, method="tools/call", params=call)
                conn.request("POST", url.path, json.dumps(body), headers)
                data = json.loads(conn.getresponse().read())["result"]
                answer = "turn 1 declined" if data["isError"] else "turn 1 approved " + data["content"][0]["text"]
                conn.close()
            else:
                answer = "turn 2 continued"
            update = {"sessionUpdate":"agent_message_chunk", "content":{"type":"text", "text":answer}}
            send(method="session/update", params={"sessionId":"fixture", "update":update})
            result = {"stopReason":"end_turn"}
        else:
            break
        send(id=msg["id"], result=result)
    """#
    #endif
}
