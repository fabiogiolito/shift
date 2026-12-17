import Foundation
import os

public struct GitError: LocalizedError, Equatable, Sendable {
    public var message: String
    public var errorDescription: String? { message }
}

public struct GitService: GitServicing {
    public init() {}

    /// How long a push may go without a word from git before it is stopped.
    var pushTimeout: TimeInterval = 60

    // MARK: - Basics

    public func isRepository(_ url: URL) async -> Bool {
        (try? await run(["rev-parse", "--git-dir"], in: url))?.status == 0
    }

    public func initRepository(_ url: URL) async throws {
        try await git(["init"], in: url)
        try await git(["add", "-A"], in: url)
        // --allow-empty: an empty folder still needs a commit for worktrees to start from.
        try await git(["commit", "--no-verify", "--allow-empty", "-m", "Initial commit"], in: url)
    }

    public func branches(repo: URL) async throws -> [String] {
        try await git(["for-each-ref", "--format=%(refname:short)", "refs/heads"], in: repo)
            .split(separator: "\n").map(String.init)
    }

    public func currentBranch(repo: URL) async throws -> String {
        try await git(["symbolic-ref", "--short", "HEAD"], in: repo)
    }

    public func branchExists(repo: URL, branch: String) async -> Bool {
        (try? await run(["show-ref", "--verify", "--quiet", "refs/heads/\(branch)"], in: repo))?.status == 0
    }

    public func isTracked(repo: URL, path: String) async -> Bool {
        (try? await run(["ls-files", "--error-unmatch", "--", path], in: repo))?.status == 0
    }

    // MARK: - Worktrees

    public func createBranch(repo: URL, name: String, from source: String) async throws {
        guard (try? await run(["check-ref-format", "--branch", name], in: repo))?.status == 0 else {
            throw GitError(message: "“\(name)” is not a valid branch name.")
        }
        guard await !branchExists(repo: repo, branch: name) else {
            throw GitError(message: "A branch named \(name) already exists.")
        }
        try await git(["branch", name, "refs/heads/\(source)"], in: repo)
    }

    public func createWorktree(repo: URL, branch: String, base: String, at path: URL) async throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A worktree that used to be at `path` and was deleted by hand still blocks the path until pruned.
        _ = try await run(["worktree", "prune"], in: repo)
        try await git(["worktree", "add", "-b", branch, path.path, base], in: repo)
    }

    public func addWorktree(repo: URL, branch: String, at path: URL) async throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try await run(["worktree", "prune"], in: repo)
        try await git(["worktree", "add", path.path, branch], in: repo)
    }

    public func repairWorktrees(repo: URL, paths: [URL]) async throws {
        try await git(["worktree", "repair"] + paths.map(\.path), in: repo)
    }

    public func removeWorktree(repo: URL, path: URL, deleteBranch: String?) async throws {
        _ = try await run(["worktree", "remove", "--force", path.path], in: repo)
        // Git refuses when it no longer knows the worktree; the directory may still be there.
        if FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
        }
        _ = try await run(["worktree", "prune"], in: repo)
        if let branch = deleteBranch, await branchExists(repo: repo, branch: branch) {
            try await git(["branch", "-D", branch], in: repo)
        }
    }

    @discardableResult
    public func commitAll(worktree: URL, message: String) async throws -> Bool {
        try await git(["add", "-A"], in: worktree)
        if try await run(["diff", "--cached", "--quiet"], in: worktree).status == 0 { return false }
        // --no-verify: this is the app snapshotting the task, the project's hooks must not block it.
        try await git(["commit", "--no-verify", "-m", message], in: worktree)
        return true
    }

    // MARK: - Setup exclusions

    static let excludeMarker = "# Added by Shift: files created by project setup commands. Shift only appends below this line."
    /// One app process, one writer at a time: tasks set up in parallel share the file.
    private static let excludeLock = NSLock()

    /// Append only: never rewrites or removes a line, whoever wrote it.
    /// ponytail: entries are never removed and apply to every checkout of the repo; keep a
    /// per-worktree list and pass it as exclude pathspecs if that turns out to hide real work.
    public func excludeUntracked(worktree: URL) async throws {
        // --directory: one entry for node_modules, not one per file in it.
        let listed = try await git(["ls-files", "--others", "--exclude-standard", "--directory",
                                    "--no-empty-directory", "-z"], in: worktree, trim: false)
        let patterns = listed.components(separatedBy: "\0").filter { !$0.isEmpty }.map(Self.excludePattern)
        guard !patterns.isEmpty else { return }
        let file = URL(fileURLWithPath: try await git(
            ["rev-parse", "--path-format=absolute", "--git-path", "info/exclude"], in: worktree))

        try Self.excludeLock.withLock {
            let existing = String(decoding: (try? Data(contentsOf: file)) ?? Data(), as: UTF8.self)
            var known = Set(existing.components(separatedBy: "\n"))
            var lines = known.contains(Self.excludeMarker) ? [] : [Self.excludeMarker]
            for pattern in patterns where known.insert(pattern).inserted { lines.append(pattern) }
            guard lines.last != Self.excludeMarker else { return }

            let text = (existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n") + lines.joined(separator: "\n") + "\n"
            let manager = FileManager.default
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !manager.fileExists(atPath: file.path) { manager.createFile(atPath: file.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
        }
    }

    /// Anchored gitignore pattern that matches exactly `path` (relative to the worktree root, a
    /// directory ends in "/"). The leading "/" also takes care of a leading "#" or "!".
    static func excludePattern(for path: String) -> String {
        var pattern = "/"
        for scalar in path.unicodeScalars {
            switch scalar {
            case "\\", "*", "?", "[": pattern += "\\\(scalar)"
            // A line cannot hold these, and U+FFFD is a byte that was not UTF-8: match them with a wildcard.
            case "\n", "\r": pattern += "?"
            case "\u{FFFD}": pattern += "*"
            default: pattern.unicodeScalars.append(scalar)
            }
        }
        // Git drops trailing spaces unless they are escaped.
        if pattern.unicodeScalars.last == " " { pattern = String(pattern.dropLast()) + "\\ " }
        return pattern
    }

    // MARK: - Diff

    public func changes(worktree: URL, base: String) async throws -> DiffSummary {
        DiffSummary(files: try await diff(worktree: worktree, base: base).map(\.change))
    }

    public func diff(worktree: URL, base: String) async throws -> [FileDiff] {
        let mergeBase = try await git(["merge-base", base, "HEAD"], in: worktree)

        // Stage everything into a throwaway index so untracked and uncommitted files are
        // included without touching the worktree's real index.
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("shift-index-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: index)
            try? FileManager.default.removeItem(atPath: index.path + ".lock")
        }
        let realIndex = try await git(["rev-parse", "--path-format=absolute", "--git-path", "index"], in: worktree)
        try? FileManager.default.copyItem(atPath: realIndex, toPath: index.path) // keeps the stat cache: fast add
        let env = ["GIT_INDEX_FILE": index.path]
        try await git(["add", "-A"], in: worktree, env: env)

        let diffArgs = ["diff", "--cached", "-M", "--no-color", "--no-ext-diff", "--no-textconv"]
        let status = try await git(diffArgs + ["--name-status", "-z", mergeBase], in: worktree, env: env)
        let patch = try await git(diffArgs + ["--patch", mergeBase], in: worktree, env: env, trim: false)
        return Self.parse(nameStatus: status, patch: patch)
    }

    public func baseContents(worktree: URL, base: String, path: String) async throws -> Data {
        let mergeBase = try await git(["merge-base", base, "HEAD"], in: worktree)
        let out = try await run(["show", "--no-textconv", "\(mergeBase):\(path)"], in: worktree)
        guard out.status == 0 else { throw GitError(message: out.stderr.isEmpty ? "git show failed (\(out.status))" : out.stderr) }
        return out.data
    }

    /// `nameStatus` is `git diff --name-status -z`, `patch` is `git diff --patch` of the same diff.
    /// Paths come from the -z output (never quoted); the patch sections are in the same order.
    static func parse(nameStatus: String, patch: String) -> [FileDiff] {
        // A line starting with "diff --git " is always a file header: hunk lines start with " ", "+", "-" or "\".
        var sections: [[String]] = []
        for line in patch.components(separatedBy: "\n") {
            if line.hasPrefix("diff --git ") { sections.append([]) } else if !sections.isEmpty { sections[sections.count - 1].append(line) }
        }
        var nextSection = 0
        func takeSection() -> [String] {
            defer { nextSection += 1 }
            return nextSection < sections.count ? sections[nextSection] : []
        }

        var result: [FileDiff] = []
        var tokens = nameStatus.components(separatedBy: "\0").makeIterator()
        while let status = tokens.next(), let letter = status.first, let first = tokens.next() {
            var change: FileChange
            switch letter {
            case "A": change = FileChange(path: first, kind: .added)
            case "D": change = FileChange(path: first, kind: .deleted)
            case "R", "C":
                guard let newPath = tokens.next() else { return result }
                change = FileChange(path: newPath, oldPath: first, kind: .renamed)
            default: change = FileChange(path: first, kind: .modified)
            }
            var lines = takeSection()
            // A type change (file <-> symlink) is printed as a delete followed by an add.
            if letter == "T" { lines += takeSection() }

            var hunks: [DiffHunk] = []
            var old = 0, new = 0
            for line in lines {
                if line.hasPrefix("@@") {
                    let parts = line.split(separator: " ")
                    guard parts.count >= 3 else { continue }
                    old = Int(parts[1].dropFirst().split(separator: ",")[0]) ?? 0
                    new = Int(parts[2].dropFirst().split(separator: ",")[0]) ?? 0
                    hunks.append(DiffHunk(header: line, lines: []))
                } else if hunks.isEmpty {
                    if line.hasPrefix("Binary files ") || line.hasPrefix("GIT binary patch") { change.isBinary = true }
                } else if let marker = line.unicodeScalars.first {
                    // unicodeScalars: a lone "\r" line from a CRLF file must not be merged into the marker.
                    let text = String(String.UnicodeScalarView(line.unicodeScalars.dropFirst()))
                    switch marker {
                    case " ":
                        hunks[hunks.count - 1].lines.append(DiffLine(kind: .context, text: text, oldNumber: old, newNumber: new))
                        old += 1; new += 1
                    case "+":
                        hunks[hunks.count - 1].lines.append(DiffLine(kind: .added, text: text, newNumber: new))
                        new += 1; change.additions += 1
                    case "-":
                        hunks[hunks.count - 1].lines.append(DiffLine(kind: .removed, text: text, oldNumber: old))
                        old += 1; change.deletions += 1
                    default: break // "\ No newline at end of file"
                    }
                }
            }
            result.append(FileDiff(change: change, hunks: hunks))
        }
        return result
    }

    // MARK: - Merge

    public func canMergeCleanly(repo: URL, branch: String, base: String) async throws -> Bool {
        try await mergedTree(repo: repo, branch: branch, base: base) != nil
    }

    public func conflictedFiles(repo: URL, branch: String, base: String) async throws -> [String] {
        let out = try await run(["merge-tree", "--write-tree", "--name-only", "--no-messages", base, branch], in: repo)
        switch out.status {
        // The merged tree's id, then one conflicted path per line.
        case 1: return out.stdout.split(separator: "\n").dropFirst().map(String.init)
        case 0: return []
        default: throw GitError(message: out.stderr)
        }
    }

    public func mergeDiff(repo: URL, branch: String, base: String) async throws -> [FileDiff] {
        // Exit 1 is a conflict: the tree is still written, with conflict markers in the conflicting files.
        let out = try await run(["merge-tree", "--write-tree", "--no-messages", base, branch], in: repo)
        guard out.status <= 1, let tree = out.stdout.split(separator: "\n").first.map(String.init) else {
            throw GitError(message: out.stderr)
        }
        let diffArgs = ["diff", "-M", "--no-color", "--no-ext-diff", "--no-textconv", base, tree]
        let status = try await git(diffArgs + ["--name-status", "-z"], in: repo)
        let patch = try await git(diffArgs + ["--patch"], in: repo, trim: false)
        return Self.parse(nameStatus: status, patch: patch)
    }

    /// A branch that never got a commit of its own is contained in base too, but nobody merged it.
    /// ponytail: "commits of its own" is read from the branch's reflog (more than the entry for its
    /// creation); record the starting commit on the task if reflogs turn out not to be reliable.
    public func isMerged(repo: URL, branch: String, base: String) async throws -> Bool {
        guard try await isAncestor(repo: repo, branch: branch, of: base) else { return false }
        let moves = try await git(["reflog", "show", "--format=%H", "refs/heads/\(branch)"], in: repo)
        return moves.split(separator: "\n").count > 1
    }

    public func isContained(repo: URL, branch: String, in base: String) async throws -> Bool {
        try await isAncestor(repo: repo, branch: branch, of: base)
    }

    public func rebase(worktree: URL, from oldBase: String, onto newBase: String) async throws -> Bool {
        let hasOld = (try? await run(["show-ref", "--verify", "--quiet", "refs/heads/\(oldBase)"], in: worktree))?.status == 0
        let forkPoint = try await git(["merge-base", hasOld ? oldBase : newBase, "HEAD"], in: worktree)
        let out = try await run(["rebase", "--onto", newBase, forkPoint], in: worktree, env: ["GIT_EDITOR": "true"])
        guard out.status != 0 else { return true }
        _ = try? await run(["rebase", "--abort"], in: worktree)
        return false
    }

    public func mergeBase(worktree: URL, base: String) async throws -> Bool {
        let out = try await run(["merge", "--no-edit", base], in: worktree, env: ["GIT_EDITOR": "true"])
        guard out.status != 0 else { return true }
        // Not a conflict (no merge in progress to abort): git's own reason.
        guard (try? await run(["merge", "--abort"], in: worktree))?.status == 0 else { throw GitError(message: out.stderr) }
        return false
    }

    private func isAncestor(repo: URL, branch: String, of base: String) async throws -> Bool {
        let out = try await run(["merge-base", "--is-ancestor", branch, base], in: repo)
        if out.status > 1 { throw GitError(message: out.stderr) }
        return out.status == 0
    }

    /// The merge is computed entirely in the object database (merge-tree + commit-tree), so a
    /// conflict is known before anything is touched and no working tree is ever half-merged.
    /// Only then is `base` moved: by a fast-forward where it is checked out (which keeps
    /// uncommitted changes, or refuses without touching anything), by update-ref otherwise.
    public func merge(repo: URL, branch: String, into base: String, message: String) async throws -> MergeResult {
        // Merged into itself it would count as merged, and cleaning up would delete it with its work.
        guard branch != base else {
            throw GitError(message: "\(branch) is the base branch itself. Pick another base branch to merge into.")
        }
        guard await branchExists(repo: repo, branch: base) else {
            throw GitError(message: "The branch \(base) no longer exists in \(repo.lastPathComponent).")
        }
        guard await branchExists(repo: repo, branch: branch) else {
            throw GitError(message: "The task's branch \(branch) no longer exists.")
        }
        return try await integrate(repo: repo, branch: branch, into: base, message: message, retrying: "merge")
    }

    /// `branch` may be any commit-ish, e.g. a remote-tracking ref. `retrying` is the action the user is
    /// told to repeat if uncommitted changes are in the way.
    private func integrate(repo: URL, branch: String, into base: String, message: String, retrying: String) async throws -> MergeResult {
        if try await isAncestor(repo: repo, branch: branch, of: base) { return .merged }
        guard let tree = try await mergedTree(repo: repo, branch: branch, base: base) else { return .conflict }

        let baseTip = try await git(["rev-parse", "--verify", "refs/heads/\(base)^{commit}"], in: repo)
        let branchTip = try await git(["rev-parse", "--verify", "\(branch)^{commit}"], in: repo)
        let commit = try await git(["commit-tree", tree, "-p", baseTip, "-p", branchTip, "-m", message], in: repo)

        if let checkout = try await worktree(of: base, repo: repo) {
            guard try await git(["rev-parse", "HEAD"], in: checkout) == baseTip else {
                throw GitError(message: "\(base) changed while merging. Try again.")
            }
            let out = try await run(["merge", "--ff-only", "--no-stat", commit], in: checkout)
            guard out.status == 0 else {
                throw GitError(message: Self.mergeFailure(out.stderr, checkout: checkout, base: base, retrying: retrying))
            }
        } else {
            try await git(["update-ref", "-m", "merge \(branch): \(message)", "refs/heads/\(base)", commit, baseTip], in: repo)
        }
        return .merged
    }

    /// Plain language for git refusing to fast-forward the checkout of `base`: usually uncommitted
    /// changes there that the merge would overwrite. Anything else: git's first line.
    static func mergeFailure(_ stderr: String, checkout: URL, base: String, retrying: String = "merge") -> String {
        let lines = stderr.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.contains("would be overwritten by merge") }) else {
            let first = lines.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? "git merge failed"
            return first.replacingOccurrences(of: #"^(error|fatal): "#, with: "", options: .regularExpression)
        }
        // The files are listed one per line, indented with a tab, right after that line.
        let files = lines[(start + 1)...].prefix { $0.hasPrefix("\t") }.map { $0.trimmingCharacters(in: .whitespaces) }
        var named = files.prefix(5).joined(separator: ", ")
        if files.count > 5 { named += " and \(files.count - 5) more" }
        return (files.isEmpty ? "" : "Uncommitted changes to \(named) would be overwritten. ")
            + "Commit or stash your changes in \(checkout.lastPathComponent) on \(base) first, then \(retrying) again."
    }

    /// Tree of merging `branch` into `base`, nil if they conflict. Touches no working tree or index.
    private func mergedTree(repo: URL, branch: String, base: String) async throws -> String? {
        let out = try await run(["merge-tree", "--write-tree", "--no-messages", base, branch], in: repo)
        switch out.status {
        case 0: return out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        case 1: return nil
        default: throw GitError(message: out.stderr)
        }
    }

    /// The worktree (main or linked) that has `branch` checked out, if any.
    private func worktree(of branch: String, repo: URL) async throws -> URL? {
        var path: String?
        for line in try await git(["worktree", "list", "--porcelain"], in: repo).components(separatedBy: "\n") {
            if line.hasPrefix("worktree ") { path = String(line.dropFirst("worktree ".count)) }
            if line == "branch refs/heads/\(branch)", let path { return URL(fileURLWithPath: path) }
        }
        return nil
    }

    // MARK: - Push

    public func remote(repo: URL, branch: String) async -> String? {
        if let upstream = try? await git(["config", "--get", "branch.\(branch).remote"], in: repo),
           !upstream.isEmpty, upstream != "." { return upstream }
        let remotes = ((try? await git(["remote"], in: repo)) ?? "").split(separator: "\n").map(String.init)
        return remotes.contains("origin") ? "origin" : remotes.first
    }

    public func remoteURL(repo: URL, remote: String) async -> String? {
        try? await git(["remote", "get-url", remote], in: repo)
    }

    public func unpushedCount(repo: URL, branch: String, remote: String) async throws -> Int {
        let range = await remoteHasBranch(repo: repo, branch: branch, remote: remote)
            ? "refs/remotes/\(remote)/\(branch)..refs/heads/\(branch)" : "refs/heads/\(branch)"
        return Int(try await git(["rev-list", "--count", range], in: repo)) ?? 0
    }

    public func push(repo: URL, branch: String, remote: String,
                     progress: @escaping @Sendable (Double) -> Void) async throws {
        let publish = await !remoteHasBranch(repo: repo, branch: branch, remote: remote)
        // --progress: git reports it without a terminal too, which also keeps a long upload from timing out.
        let args = ["push", "--progress"] + (publish ? ["-u"] : []) + [remote, branch]
        let onOutput: @Sendable (String) -> Void = { if let fraction = Self.pushProgress($0) { progress(fraction) } }
        var failure = try await gitOverNetwork(args, repo: repo, remote: remote, onOutput: onOutput)
        if let output = failure, Self.isBehindRemote(output) {
            try await bringInRemoteChanges(repo: repo, branch: branch, remote: remote)
            failure = try await gitOverNetwork(args, repo: repo, remote: remote, onOutput: onOutput)
        }
        if let failure { throw await pushError(failure, repo: repo, remote: remote, branch: branch) }
    }

    /// The last "Writing objects: 45% (…)" in git's progress output, as 0.45. nil if it has none.
    static func pushProgress(_ output: String) -> Double? {
        output.matches(of: #/Writing objects:\s+(\d+)%/#).last.flatMap { Double($0.1) }.map { $0 / 100 }
    }

    // MARK: - Pull requests

    public func pullRequests(repo: URL, github: String) async throws -> [String: PullRequest] {
        // ponytail: the newest 200 of the repo's pull requests; a task's older than that shows as having none.
        let command = (["gh", "pr", "list", "-R", github, "--state", "all", "--limit", "200",
                        "--json", "number,url,state,headRefName,headRefOid"]).map(Self.quoted).joined(separator: " ")
        let (result, _) = try await shell(command, repo: repo, env: ["GH_PROMPT_DISABLED": "1", "LC_ALL": "C"])
        guard result.exitCode == 0 else { throw GitError(message: result.output) }
        return try Self.parsePullRequests(result.output)
    }

    public func createPullRequest(repo: URL, github: String, base: String, branch: String,
                                  title: String, body: String) async throws -> PullRequest {
        let env = ["GH_PROMPT_DISABLED": "1", "LC_ALL": "C"]
        func gh(_ args: [String]) async throws -> CommandResult {
            let (result, timedOut) = try await shell(args.map(Self.quoted).joined(separator: " "), repo: repo, env: env)
            if timedOut { throw GitError(message: "GitHub took too long to answer and was stopped.") }
            return result
        }
        let created = try await gh(Self.createPullRequestArguments(github: github, base: base, branch: branch, title: title, body: body))
        // gh: "a pull request for branch … already exists": that one is picked up.
        guard created.exitCode == 0 || created.output.contains("already exists") else { throw GitError(message: created.output) }
        let viewed = try await gh(["gh", "pr", "view", branch, "-R", github, "--json", "number,url,state,headRefName,headRefOid"])
        guard viewed.exitCode == 0 else { throw GitError(message: viewed.output) }
        let json = viewed.output.components(separatedBy: "\n").last { $0.hasPrefix("{") } ?? ""
        return try JSONDecoder().decode(PullRequest.self, from: Data(json.utf8))
    }

    static func createPullRequestArguments(github: String, base: String, branch: String, title: String, body: String) -> [String] {
        ["gh", "pr", "create", "-R", github, "--base", base, "--head", branch, "--title", title, "--body", body]
    }

    /// `gh`'s JSON (newest first) by head branch. The login shell's own output may come before it.
    static func parsePullRequests(_ output: String) throws -> [String: PullRequest] {
        let json = output.components(separatedBy: "\n").last { $0.hasPrefix("[") } ?? "[]"
        let list = try JSONDecoder().decode([PullRequest].self, from: Data(json.utf8))
        return Dictionary(list.map { ($0.headRefName, $0) }, uniquingKeysWith: { newest, _ in newest })
    }

    public func fetchPullRequest(repo: URL, number: Int, remote: String) async throws {
        if let failure = try await gitOverNetwork(["fetch", remote, "refs/pull/\(number)/head"], repo: repo, remote: remote) {
            throw GitError(message: failure)
        }
    }

    public func fastForward(repo: URL, branch: String, remote: String) async throws {
        let tracking = "refs/remotes/\(remote)/\(branch)"
        if let failure = try await gitOverNetwork(["fetch", remote, "+refs/heads/\(branch):\(tracking)"], repo: repo, remote: remote) {
            throw GitError(message: failure)
        }
        _ = try await moveForward(repo: repo, branch: branch, to: tracking, retrying: "pull")
    }

    public func pull(repo: URL, branch: String, remote: String) async throws -> MergeResult {
        try await pull(repo: repo, branch: branch, remote: remote, retrying: "pull")
    }

    /// `retrying`: the action the user is told to repeat if uncommitted changes are in the way.
    private func pull(repo: URL, branch: String, remote: String, retrying: String) async throws -> MergeResult {
        let tracking = "refs/remotes/\(remote)/\(branch)"
        if let failure = try await gitOverNetwork(["fetch", remote, "+refs/heads/\(branch):\(tracking)"], repo: repo, remote: remote) {
            throw await pushError(failure, repo: repo, remote: remote, branch: branch, verb: "pull from")
        }
        if try await moveForward(repo: repo, branch: branch, to: tracking, retrying: retrying) { return .merged }
        return try await integrate(repo: repo, branch: tracking, into: branch,
                                   message: "Merge \(remote)/\(branch) into \(branch)", retrying: retrying)
    }

    /// Fast-forwards `branch` to `target` if it can; false if `branch` has commits of its own.
    private func moveForward(repo: URL, branch: String, to target: String, retrying: String) async throws -> Bool {
        guard try await isAncestor(repo: repo, branch: "refs/heads/\(branch)", of: target) else { return false }
        if let checkout = try await worktree(of: branch, repo: repo) {
            let out = try await run(["merge", "--ff-only", "--no-stat", target], in: checkout)
            guard out.status == 0 else {
                throw GitError(message: Self.mergeFailure(out.stderr, checkout: checkout, base: branch, retrying: retrying))
            }
        } else {
            try await git(["update-ref", "refs/heads/\(branch)", target], in: repo)
        }
        return true
    }

    /// Fetches `branch` and merges it in, never rewriting local commits. Throws if they conflict.
    private func bringInRemoteChanges(repo: URL, branch: String, remote: String) async throws {
        if try await pull(repo: repo, branch: branch, remote: remote, retrying: "push") == .conflict {
            throw GitError(message: "\(remote) has changes that conflict with your \(branch). Merge them in your usual Git tool, then push again.")
        }
    }

    private func pushError(_ output: String, repo: URL, remote: String, branch: String, verb: String = "push to") async -> GitError {
        let url = (try? await git(["remote", "get-url", remote], in: repo)) ?? remote
        return GitError(message: Self.pushFailure(output, remote: remote, url: url, branch: branch, verb: verb))
    }

    /// Runs a git command that talks to `remote`. Returns its output if it failed, nil if it worked.
    private func gitOverNetwork(_ gitArgs: [String], repo: URL, remote: String,
                                onOutput: (@Sendable (String) -> Void)? = nil) async throws -> String? {
        let args = ["env", "-u", "GIT_DIR", "-u", "GIT_WORK_TREE", "-u", "GIT_INDEX_FILE", "/usr/bin/git"] + gitArgs
        let command = args.map(Self.quoted).joined(separator: " ")
        // Through the login shell like the agents: credential helpers and SSH agents set up there (gh, a
        // Homebrew PATH, a custom SSH_AUTH_SOCK) must work from the app too. Nothing may ask for a password:
        // an empty GIT_ASKPASS also overrides core.askPass and SSH_ASKPASS.
        let env = ["GIT_TERMINAL_PROMPT": "0", "GIT_ASKPASS": "", "SSH_ASKPASS": "", "SSH_ASKPASS_REQUIRE": "never",
                   "LC_ALL": "C"]
        let (result, timedOut) = try await shell(command, repo: repo, env: env, onOutput: onOutput)
        guard result.exitCode != 0 else { return nil }
        if timedOut { throw GitError(message: "\(remote) took too long to answer and was stopped. Try again.") }
        return result.output
    }

    /// Runs a command through the login shell, stopping it once it has printed nothing for `pushTimeout`.
    private func shell(_ command: String, repo: URL, env: [String: String],
                       onOutput: (@Sendable (String) -> Void)? = nil) async throws -> (CommandResult, timedOut: Bool) {
        let lastOutput = OSAllocatedUnfairLock(initialState: Date())
        let work = Task {
            try await runShellCommand(command, directory: repo, environment: env) { chunk in
                lastOutput.withLock { $0 = Date() }
                onOutput?(String(decoding: chunk, as: UTF8.self))
            }
        }
        let timeout = pushTimeout
        let timer = Task {
            while true {
                let quiet = lastOutput.withLock { Date().timeIntervalSince($0) }
                if quiet >= timeout { work.cancel(); return }
                try await Task.sleep(nanoseconds: UInt64((timeout - quiet) * 1_000_000_000))
            }
        }
        defer { timer.cancel() }
        let result = try await work.value
        return (result, work.isCancelled)
    }

    private static func quoted(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func remoteHasBranch(repo: URL, branch: String, remote: String) async -> Bool {
        (try? await run(["show-ref", "--verify", "--quiet", "refs/remotes/\(remote)/\(branch)"], in: repo))?.status == 0
    }

    private static func isBehindRemote(_ output: String) -> Bool {
        ["[rejected]", "non-fast-forward", "fetch first"].contains { output.localizedCaseInsensitiveContains($0) }
    }

    /// Plain language for the usual ways a push fails; anything else: git's first line.
    static func pushFailure(_ output: String, remote: String, url: String, branch: String, verb: String = "push to") -> String {
        func has(_ needles: String...) -> Bool { needles.contains { output.localizedCaseInsensitiveContains($0) } }
        if isBehindRemote(output) {
            // `push` already brought the remote's changes in once: it moved again in the meantime.
            return "\(branch) changed on \(remote) while pushing. Try again."
        }
        if has("Authentication failed", "could not read Username", "could not read Password", "Permission denied (",
               "terminal prompts disabled", "Invalid username or password", "returned error: 403", "returned error: 401") {
            return "Couldn't sign in to \(host(of: url)). Check your Git credentials."
        }
        if has("Could not resolve host", "Could not resolve hostname", "Connection refused", "Connection timed out",
               "Operation timed out", "Network is unreachable", "Failed to connect", "Connection reset", "unable to access") {
            return "Couldn't reach \(host(of: url)). Check your internet connection and try again."
        }
        // The server said no (a hook, a branch rule, its own error): its reason is in parentheses.
        if let reason = output.firstMatch(of: #/\[remote rejected\][^(\n]*\((.+)\)/#)?.1 {
            return "\(host(of: url)) refused the push: \(reason)"
        }
        // The login shell's own output may come first: git's error line, if there is one, says the most.
        // \r too: --progress redraws its lines in place. Its lines are not the error.
        let progress = ["Enumerating objects:", "Counting objects:", "Delta compression", "Compressing objects:",
                        "Writing objects:", "Total "]
        let lines = output.components(separatedBy: .newlines).filter { line in
            !line.trimmingCharacters(in: .whitespaces).isEmpty && !progress.contains { line.hasPrefix($0) }
        }
        let line = lines.first { $0.hasPrefix("fatal: ") || $0.hasPrefix("error: ") } ?? lines.first ?? "git push failed"
        return "Could not \(verb) \(remote): "
            + line.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: #"^(error|fatal): "#, with: "", options: .regularExpression)
    }

    /// "github.com" for https://github.com/a/b.git, ssh://git@host:22/x and git@github.com:a/b.git; else the URL.
    static func host(of url: String) -> String {
        if url.contains("://") { return URL(string: url)?.host ?? url }
        if let colon = url.firstIndex(of: ":"), !url[..<colon].contains("/") {
            return String(url[..<colon].split(separator: "@").last ?? Substring(url))
        }
        return url
    }

    // MARK: - Process

    private struct Output {
        var status: Int32; var data: Data; var stderr: String
        var stdout: String { String(decoding: data, as: UTF8.self) }
    }

    /// Runs git and throws git's stderr on a non-zero exit. Returns trimmed stdout.
    @discardableResult
    private func git(_ args: [String], in dir: URL, env: [String: String] = [:], trim: Bool = true) async throws -> String {
        let out = try await run(args, in: dir, env: env)
        guard out.status == 0 else {
            throw GitError(message: out.stderr.isEmpty ? "git \(args.first ?? "") failed (\(out.status))" : out.stderr)
        }
        return trim ? out.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : out.stdout
    }

    private func run(_ args: [String], in dir: URL, env: [String: String] = [:]) async throws -> Output {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                process.arguments = args
                process.currentDirectoryURL = dir
                var environment = ProcessInfo.processInfo.environment
                for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"] { environment[key] = nil }
                environment["GIT_TERMINAL_PROMPT"] = "0"
                environment["LC_ALL"] = "C"
                process.environment = environment.merging(env) { $1 }
                let out = Pipe(), err = Pipe()
                process.standardOutput = out
                process.standardError = err
                process.standardInput = FileHandle.nullDevice
                do { try process.run() } catch { return continuation.resume(throwing: error) }

                // Drain both pipes at once, or a chatty git blocks on the one nobody reads.
                var errData = Data()
                let group = DispatchGroup()
                DispatchQueue.global().async(group: group) { errData = err.fileHandleForReading.readDataToEndOfFile() }
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                process.waitUntilExit()
                continuation.resume(returning: Output(
                    status: process.terminationStatus,
                    data: outData,
                    stderr: String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        }
    }
}
