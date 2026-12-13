import XCTest
@testable import ShiftCore

/// `gemini --acp` lines as Gemini CLI 0.73 writes them (its acpSession.ts), cut down to the fields that matter.
final class GeminiTests: XCTestCase {
    private let session = "1d32c7c4-7cf8-49ad-8e50-2651fd8e1a9a"
    private var initialized: String { #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":true}}}}"# }
    private var created: String { #"{"jsonrpc":"2.0","id":2,"result":{"sessionId":"\#(session)","modes":{"currentModeId":"yolo"}}}"# }
    private func update(_ body: String) -> String {
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(session)","update":\#(body)}}"#
    }
    private func chunk(_ text: String) -> String { update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\#(text)"}}"#) }
    private var shell: String { update(#"{"sessionUpdate":"tool_call","toolCallId":"run_shell_command-1","status":"in_progress","title":"pnpm test","content":[],"locations":[],"kind":"execute"}"#) }
    private var shellDone: String { update(#"{"sessionUpdate":"tool_call_update","toolCallId":"run_shell_command-1","status":"completed","title":"pnpm test","content":[{"type":"content","content":{"type":"text","text":"1 passed"}}],"kind":"execute"}"#) }
    private var edit: String { update(#"{"sessionUpdate":"tool_call","toolCallId":"replace-2","status":"in_progress","title":"app/page.tsx: Hello => Hi","content":[],"locations":[{"path":"/w/app/page.tsx"}],"kind":"edit"}"#) }
    private var editDone: String { update(#"{"sessionUpdate":"tool_call_update","toolCallId":"replace-2","status":"failed","content":[{"type":"content","content":{"type":"text","text":"File not found"}}],"kind":"edit"}"#) }
    private var permission: String { #"{"jsonrpc":"2.0","id":0,"method":"session/request_permission","params":{"sessionId":"s","options":[{"optionId":"proceed_always","name":"Allow for this session","kind":"allow_always"},{"optionId":"proceed_once","name":"Allow","kind":"allow_once"},{"optionId":"cancel","name":"Reject","kind":"reject_once"}],"toolCall":{"toolCallId":"run_shell_command-3","status":"pending","title":"npm install","locations":[],"kind":"execute"}}}"# }
    private var finished: String { #"{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn","usage":{"inputTokens":10,"outputTokens":5}}}"# }

    private func turn(_ lines: [String], resume: String? = nil, manual: Bool = true) -> (TurnState, [String], [[String]]) {
        var state = TurnState(sessionID: resume)
        var activities: [String] = [], written: [[String]] = []
        for line in lines {
            if let activity = GeminiStream.parse(line, &state, prompt: "Do it", resume: resume, cwd: "/w", manual: manual) {
                activities.append(activity)
            }
            written.append(state.outgoing)
            state.outgoing = []
        }
        return (state, activities, written)
    }

    func testTurn() throws {
        let (state, activities, written) = turn([initialized, created, chunk("SHIFT_TITLE: Greeting\\n"), chunk("Working."), shell, shellDone,
                                                 edit, permission, chunk("Done.\\n\\nSHIFT_STATUS: completed\\n"), chunk("Said hi."), finished])
        XCTAssertEqual(written[0], [#"{"id":2,"jsonrpc":"2.0","method":"session/new","params":{"cwd":"/w","mcpServers":[]}}"# + "\n"])
        let prompt = try XCTUnwrap(jsonObject(try XCTUnwrap(written[1].first).trimmingCharacters(in: .newlines)))
        XCTAssertEqual(prompt["method"] as? String, "session/prompt")
        XCTAssertEqual((prompt["params"] as? [String: Any])?["sessionId"] as? String, session)
        XCTAssertEqual(((prompt["params"] as? [String: Any])?["prompt"] as? [[String: Any]])?.first?["text"] as? String, "Do it")
        XCTAssertEqual(state.sessionID, session)
        XCTAssertEqual(activities, ["Running pnpm test", "Editing page.tsx"])
        XCTAssertEqual(state.approvals, [.init(id: "0", summary: "Run `npm install`")])
        XCTAssertTrue(state.closeInput)
        XCTAssertEqual(OutcomeProtocol.parse(finalMessage: state.finalMessage, exitCode: 0), .completed(summary: "Said hi."))
        XCTAssertEqual(GeminiAdapter.reply(to: permission, allow: true, message: nil).line,
                       #"{"id":0,"jsonrpc":"2.0","result":{"outcome":{"optionId":"proceed_once","outcome":"selected"}}}"# + "\n")
        XCTAssertEqual(GeminiAdapter.reply(to: permission, allow: false, message: "x").line,
                       #"{"id":0,"jsonrpc":"2.0","result":{"outcome":{"optionId":"cancel","outcome":"selected"}}}"# + "\n")
    }

    func testTheMessageBeforeAToolCallIsWholeForTheTitle() {
        var state = TurnState()
        for line in [initialized, created, chunk("SHIFT_TITLE: Greeting\\nSHIFT_SCREENSHOT: /\\n"), shell] {
            _ = GeminiStream.parse(line, &state, prompt: "p", resume: nil, cwd: "/w")
        }
        XCTAssertEqual(OutcomeProtocol.described(in: state.finalMessage ?? "").title, "Greeting")
    }

    func testResumeLoadsTheSessionAndSkipsItsReplay() {
        let replay = chunk("An old answer.")
        let loaded = #"{"jsonrpc":"2.0","id":2,"result":{"modes":{"currentModeId":"default"}}}"#
        let (state, _, written) = turn([initialized, replay, loaded, chunk("New."), finished], resume: "abc")
        XCTAssertEqual(written[0], [#"{"id":2,"jsonrpc":"2.0","method":"session/load","params":{"cwd":"/w","mcpServers":[],"sessionId":"abc"}}"# + "\n"])
        XCTAssertEqual(state.sessionID, "abc")
        XCTAssertEqual(state.finalMessage, "New.")
    }

    func testDeniesPermissionsOutsideManual() {
        let (state, _, written) = turn([permission], manual: false)
        XCTAssertEqual(state.approvals, [])
        XCTAssertEqual(written[0], [#"{"id":0,"jsonrpc":"2.0","result":{"outcome":{"optionId":"cancel","outcome":"selected"}}}"# + "\n"])
    }

    func testFailures() {
        let signedOut = #"{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Gemini API key is missing or not configured."}}"#
        let (state, _, _) = turn([initialized, signedOut])
        XCTAssertTrue(state.cliFailed && state.closeInput)
        XCTAssertTrue(OutcomeProtocol.isSignedOut(state.error ?? ""))

        let nested = #"{"jsonrpc":"2.0","id":3,"error":{"code":400,"message":"{\"error\":{\"message\":\"{\\n  \\\"error\\\": {\\n    \\\"code\\\": 400,\\n    \\\"message\\\": \\\"API key not valid. Please pass a valid API key.\\\"\\n  }\\n}\\n\",\"code\":400}}"}}"#
        let (failed, _, _) = turn([initialized, created, nested])
        XCTAssertEqual(failed.error, "API key not valid. Please pass a valid API key.")
        XCTAssertEqual(OutcomeProtocol.parse(finalMessage: nil, exitCode: 0, error: failed.error, cliFailed: failed.cliFailed),
                       .blocked(reason: "API key not valid. Please pass a valid API key."))
        XCTAssertTrue(TaskItem.isUsageLimit("You have exhausted your daily quota on this model."))
    }

    func testArguments() {
        func arguments(_ permissions: AgentPermissions, model: String? = nil) -> [String] {
            GeminiAdapter.arguments(for: AgentRequest(prompt: "p", worktree: URL(fileURLWithPath: "/w"), permissions: permissions, model: model))
        }
        XCTAssertEqual(arguments(.bypass), ["--acp", "--skip-trust", "--approval-mode", "yolo"])
        XCTAssertEqual(arguments(.auto), ["--acp", "--skip-trust", "--approval-mode", "auto_edit"])
        XCTAssertEqual(arguments(.manual, model: "gemini-3.8-flash"), ["--acp", "--skip-trust", "--approval-mode", "default", "--model", "gemini-3.8-flash"])
    }

    /// `gemini models --output-format json`, signed in with access to preview models.
    func testModelsFromTheList() {
        let list = Data(#"""
        Warning: something Node printed
        [{"modelId":"auto","id":"auto","name":"Auto","displayName":"Auto","description":"Let Gemini CLI decide"},
         {"modelId":"gemini-3.1-pro-preview-customtools","id":"gemini-3.1-pro-preview-customtools","name":"gemini-3.1-pro-preview","displayName":"gemini-3.1-pro-preview"},
         {"modelId":"gemini-3.8-flash","id":"gemini-3.8-flash","name":"gemini-3.8-flash","displayName":"gemini-3.8-flash"}]
        """#.utf8)
        XCTAssertEqual(GeminiAdapter.models(fromList: list), [
            AgentModel(id: "auto", name: "Auto"),
            AgentModel(id: "gemini-3.1-pro-preview-customtools", name: "Gemini 3.1 Pro Preview"),
            AgentModel(id: "gemini-3.8-flash", name: "Gemini 3.8 Flash"),
        ])
        XCTAssertEqual(GeminiAdapter.models(fromList: Data("not json".utf8)), [])
    }

    // MARK: Transcript

    func testLogReadsAsAConversation() {
        let replay = update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Replayed."}}"#)
        let log = [RunMarker.line(agent: .gemini, promptIDs: []).trimmingCharacters(in: .newlines), initialized, replay, created,
                   chunk("Looking."), shell, shellDone, edit, editDone, permission, chunk("All "), chunk("done.\\nSHIFT_STATUS: completed"), finished]
        var parser = TranscriptParser(agent: .gemini)
        _ = parser.feed(Data((log.joined(separator: "\n") + "\n").utf8))
        XCTAssertEqual(parser.turns.count, 1)
        let sections = parser.turns[0].sections
        guard sections.count == 4, case .message(_, let first) = sections[0], case .steps(_, let steps) = sections[1],
              case .approval(_, let approval) = sections[2], case .message(_, let last) = sections[3] else {
            return XCTFail("\(sections)")
        }
        XCTAssertEqual(first, "Looking.")
        XCTAssertEqual(steps.map(\.title), ["pnpm test", "Edited page.tsx"])
        XCTAssertEqual(steps[0].preview, "1 passed")
        XCTAssertEqual(steps[1].failure, "File not found")
        XCTAssertEqual(approval, "Run `npm install`")
        XCTAssertEqual(last, "All done.")
        XCTAssertTrue(parser.turns[0].isFinished)

        let readable = Transcript.readable(log.joined(separator: "\n"), agent: .gemini)
        XCTAssertFalse(readable.contains("Replayed."))
        XCTAssertTrue(readable.contains("Looking.\n\n→ Running pnpm test"), readable)
        XCTAssertTrue(readable.contains("All done."), readable)
        XCTAssertTrue(readable.contains("——— Turn finished"), readable)
    }

    // MARK: Wire

    func testOlderPeersGetNoGemini() throws {
        var project = Project(name: "p", repoPath: "/p", baseBranch: "main", defaultAgent: .gemini)
        project.models = [.gemini: "gemini-3.8-flash", .codex: "gpt"]
        var snapshot = RemoteSnapshot()
        snapshot.projects = [project]
        snapshot.models = [.gemini: [AgentModel(id: "a", name: "A")], .claudeCode: []]
        guard case .snapshot(let old)? = ServerMessage.snapshot(snapshot).forWire(3) else { return XCTFail() }
        XCTAssertEqual(old.projects[0].defaultAgent, .claudeCode)
        XCTAssertEqual(old.projects[0].models, [.codex: "gpt"])
        XCTAssertEqual(old.models, [.claudeCode: []])
        XCTAssertNil(ServerMessage.usage(.gemini, nil).forWire(3))
        XCTAssertEqual(ServerMessage.snapshot(snapshot).forWire(Wire.version), .snapshot(snapshot))
        // A future agent this build doesn't know reads as Claude Code rather than failing the whole message.
        XCTAssertEqual(try JSONDecoder().decode([AgentKind].self, from: Data(#"["gemini","someday"]"#.utf8)), [.gemini, .claudeCode])
    }
}
