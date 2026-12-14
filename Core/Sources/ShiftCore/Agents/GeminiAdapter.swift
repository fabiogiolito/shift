import Foundation

/// Google's Antigravity CLI (`agy`, which replaced Gemini CLI), run as `agy acp`: the Agent Client Protocol,
/// JSON-RPC over stdin/stdout, which, unlike `-p --output-format stream-json`, can ask the host for approvals.
/// Its stored kind stays `gemini`, from when it ran Gemini CLI.
public struct GeminiAdapter: AgentAdapter {
    public let kind = AgentKind.gemini

    public init() {}

    // MARK: Permissions — review here

    /// Bypass: `--dangerously-skip-permissions`, every tool call approved.
    /// Auto: the session's `auto` mode: edits inside the worktree approved, commands run in agy's terminal sandbox,
    /// its own review clears what would leave it. Where the account has no Auto mode, `accept-edits` (see `GeminiStream`).
    /// Whatever still asks is denied, since nobody is asked.
    /// Manual: the `default` mode; every permission request goes to the user as `session/request_permission`.
    static func arguments(for request: AgentRequest) -> [String] {
        request.permissions == .bypass ? ["acp", "--dangerously-skip-permissions"] : ["acp"]
    }

    /// The ACP session mode to switch to, nil for the default.
    static func mode(_ permissions: AgentPermissions) -> String? { permissions == .auto ? "auto" : nil }

    public func detect() async -> AgentInstallation? {
        await Task.detached { AgentEnvironment.detect(.gemini) }.value
    }

    /// What `agy models` lists for the account. Signed out it prints only an error, and the list is empty.
    /// It prints nothing unless its output is a terminal, so it runs under `script`, which gives it one.
    public func models() async -> [AgentModel] {
        await Task.detached {
            guard let agy = AgentEnvironment.detect(.gemini)?.path,
                  let output = AgentEnvironment.capture("/usr/bin/script", ["-q", "/dev/null", agy, "models"],
                                                        environment: AgentEnvironment.loginShell, timeout: 20)
            else { return [] }
            return Self.models(fromList: output)
        }.value
    }

    /// One model a line, its id padded to a column, then its name: `gemini-4-neon-xhigh   Gemini 4 Neon (XHigh)`.
    /// Anything else ("Fetching available models...", "Error: …") is skipped, and so is the terminal's spinner: what a
    /// line's last carriage return left, without escape codes.
    static func models(fromList output: String) -> [AgentModel] {
        output.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
            .components(separatedBy: "\n").compactMap { row in
            let line = row.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\r").last ?? ""
            guard let gap = line.range(of: #"\s{2,}"#, options: .regularExpression) else { return nil }
            let id = line[..<gap.lowerBound].trimmingCharacters(in: .whitespaces)
            let name = line[gap.upperBound...].trimmingCharacters(in: .whitespaces)
            guard !id.isEmpty, !name.isEmpty, id.range(of: #"^[A-Za-z0-9._/-]+$"#, options: .regularExpression) != nil else { return nil }
            return AgentModel(id: id, name: name)
        }
    }

    public func run(_ request: AgentRequest) -> AsyncStream<AgentEvent> {
        // Shift's instructions go with the prompt, as for Codex.
        let prompt = request.prompt + "\n\n" + (request.instructions ?? (request.chat ? OutcomeProtocol.chatInstructions + request.chatContext
            : OutcomeProtocol.instructions(firstTurn: request.needsDescription, description: request.description,
                                           screenshots: request.screenshots, server: request.environment["PORT"] != nil,
                                           control: request.environment["SHIFT_ACCESS"] != nil,
                                           tags: request.tags)))
        let session = request.sessionID, cwd = request.worktree.path, manual = request.permissions == .manual
        let mode = Self.mode(request.permissions), model = request.model
        return runAgentProcess(kind: kind, request: request, arguments: { Self.arguments(for: $0) },
                               stdin: GeminiStream.initialize,
                               parse: { GeminiStream.parse($0, &$1, prompt: prompt, resume: session, cwd: cwd, manual: manual,
                                                           mode: mode, model: model) },
                               reply: Self.reply, send: Self.send)
    }

    /// A follow-up runs next, in the same session.
    // ponytail: agy can steer a running turn with a second `session/prompt`; unused until it's tried signed in.
    @Sendable static func send(_ text: String, _ state: inout TurnState) -> String? { nil }

    /// Answers a permission request. agy takes no message with a denial.
    @Sendable static func reply(to line: String, allow: Bool, message: String?) -> (line: String, deliveredMessage: Bool) {
        let request = jsonObject(line) ?? [:]
        return (GeminiStream.permissionReply(request["params"] as? [String: Any] ?? [:], id: request["id"] ?? NSNull(), allow: allow), false)
    }
}
