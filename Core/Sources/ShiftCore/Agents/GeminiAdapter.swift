import Foundation

/// Google's Gemini CLI (`npm install -g @google/gemini-cli`), run as `gemini --acp`: the Agent Client Protocol,
/// JSON-RPC over stdin/stdout, which, unlike `-p --output-format stream-json`, can ask the host for approvals.
public struct GeminiAdapter: AgentAdapter {
    public let kind = AgentKind.gemini

    public init() {}

    // MARK: Permissions — review here

    /// Gemini CLI's approval modes. `--skip-trust` trusts the worktree for the run: in a folder it doesn't trust it
    /// falls back to asking for everything.
    /// Bypass: YOLO, every tool call approved.
    /// Auto: auto_edit; edits are approved, anything else that would prompt (shell commands, the web) is denied,
    /// since nobody is asked. Gemini CLI has no automatic reviewer like the others.
    // ponytail: commands can't run at all in Auto; its macOS sandbox (`GEMINI_SANDBOX=sandbox-exec`) with YOLO is
    // the upgrade, once it works under `--acp` and can write to the worktree's shared .git directory.
    /// Manual: the default mode; every permission request goes to the user as `session/request_permission`.
    static func autonomyArguments(_ permissions: AgentPermissions) -> [String] {
        switch permissions {
        case .bypass: ["--approval-mode", "yolo"]
        case .auto: ["--approval-mode", "auto_edit"]
        case .manual: ["--approval-mode", "default"]
        }
    }

    static func arguments(for request: AgentRequest) -> [String] {
        var arguments = ["--acp", "--skip-trust"] + autonomyArguments(request.permissions)
        if let model = request.model { arguments += ["--model", model] }
        return arguments
    }

    public func detect() async -> AgentInstallation? {
        await Task.detached { AgentEnvironment.detect(.gemini) }.value
    }

    /// What `gemini models` lists: the account's models (preview ones only when it has access), its own catalog.
    public func models() async -> [AgentModel] {
        await Task.detached {
            guard let gemini = AgentEnvironment.detect(.gemini)?.path,
                  let output = AgentEnvironment.capture(gemini, ["models", "--output-format", "json"],
                                                        environment: AgentEnvironment.loginShell, timeout: 20)
            else { return [] }
            return Self.models(fromList: Data(output.utf8))
        }.value
    }

    /// `[{"id": "gemini-3.5-flash", "displayName": "gemini-3.5-flash", …}, …]`. Bare ids read as "Gemini 3.5 Flash".
    static func models(fromList data: Data) -> [AgentModel] {
        // Anything Node printed before the JSON (a warning) is skipped.
        let start = data.firstIndex(of: UInt8(ascii: "[")) ?? data.startIndex
        let list = (try? JSONSerialization.jsonObject(with: data[start...]) as? [[String: Any]]) ?? []
        return list.compactMap { model in
            guard let id = model["id"] as? String ?? model["modelId"] as? String else { return nil }
            let name = model["displayName"] as? String ?? model["name"] as? String ?? id
            return AgentModel(id: id, name: name.hasPrefix("gemini-") ? Self.readable(name) : name)
        }
    }

    /// "gemini-3.1-pro-preview" → "Gemini 3.1 Pro Preview"
    static func readable(_ id: String) -> String {
        id.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    public func run(_ request: AgentRequest) -> AsyncStream<AgentEvent> {
        // No system prompt to append to: Shift's instructions go with the prompt, as for Codex.
        let prompt = request.prompt + "\n\n" + (request.instructions ?? (request.chat ? OutcomeProtocol.chatInstructions + request.chatContext
            : OutcomeProtocol.instructions(firstTurn: request.needsDescription, description: request.description,
                                           screenshots: request.screenshots, server: request.environment["PORT"] != nil,
                                           control: request.environment["SHIFT_ACCESS"] != nil,
                                           tags: request.tags)))
        let session = request.sessionID, cwd = request.worktree.path, manual = request.permissions == .manual
        return runAgentProcess(kind: kind, request: request, arguments: { Self.arguments(for: $0) },
                               stdin: GeminiStream.initialize,
                               parse: { GeminiStream.parse($0, &$1, prompt: prompt, resume: session, cwd: cwd, manual: manual) },
                               reply: Self.reply, send: Self.send)
    }

    /// A follow-up can't join the turn in progress: a second prompt would cancel it. It runs next, in the same session.
    @Sendable static func send(_ text: String, _ state: inout TurnState) -> String? { nil }

    /// Answers a permission request. Gemini CLI takes no message with a denial.
    @Sendable static func reply(to line: String, allow: Bool, message: String?) -> (line: String, deliveredMessage: Bool) {
        let request = jsonObject(line) ?? [:]
        return (GeminiStream.permissionReply(request["params"] as? [String: Any] ?? [:], id: request["id"] ?? NSNull(), allow: allow), false)
    }
}
