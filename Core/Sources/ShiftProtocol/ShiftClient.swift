import Foundation
import Observation

/// One Mac's Shift, as a phone or another Mac sees it: its live state, kept up over the WebSocket, and its commands.
/// Task IDs in here are this side's (`TaskIDMap`), already mapped. Notifications and anything else the app does with
/// what arrives are the app's: see `onTaskChanged`.
@MainActor
@Observable
public final class ShiftClient {
    public enum Link: Equatable, Sendable {
        case connecting, online, offline
        /// The Mac said no: this device was revoked, or the Mac doesn't know yet who owns it.
        case refused
    }

    public let pairing: Pairing
    public private(set) var state = RemoteSnapshot()
    public private(set) var link = Link.connecting
    /// A snapshot arrived at least once, so `state` means something.
    public private(set) var hasState = false
    /// From the Mac's hello. Nil until then, and from a Mac before Wire 3.
    public private(set) var machine: UUID?
    public private(set) var name: String?
    /// Why it last couldn't connect, as the system said it.
    public private(set) var failure: String?

    /// A task from this Mac changed: its status before (nil: new), and the task now.
    @ObservationIgnored public var onTaskChanged: ((TaskStatus?, TaskItem) -> Void)?

    @ObservationIgnored private let device: String
    @ObservationIgnored private var map = TaskIDMap()
    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var nextID = 1
    @ObservationIgnored private var waiting: [Int: CheckedContinuation<(RemoteResult?, String?), Never>] = [:]
    @ObservationIgnored private var streams: [AgentLog: LogStream] = [:]

    /// `device`: what this device is called, shown on the Mac with its paired devices.
    public init(pairing: Pairing, device: String) {
        self.pairing = pairing
        self.device = device
    }

    /// What it's called in the UI: the Mac's name once known, or else its address.
    public var displayName: String { name ?? pairing.server.host ?? "Mac" }

    // MARK: Connection

    /// Connects, and keeps connecting until `disconnect()`: 1 second after a failure, doubling up to 15.
    public func connect() {
        run?.cancel()
        socket?.cancel()
        run = Task { [weak self] in
            var delay = 1.0
            while !Task.isCancelled, let self {
                if await self.session() { delay = 1 }
                guard !Task.isCancelled else { return }
                try? await Task.sleep(for: .seconds(delay))
                delay = min(delay * 2, 15)
            }
        }
    }

    /// Coming back to the foreground: don't wait out the delay before the next try.
    public func reconnectNow() {
        if link != .online { connect() }
    }

    public func disconnect() {
        run?.cancel()
        run = nil
        socket?.cancel()
        socket = nil
    }

    /// One connection, until it's over. True if it got as far as hearing from the Mac.
    private func session() async -> Bool {
        var request = URLRequest(url: pairing.url(path: Wire.socketPath))
        request.setValue("Bearer \(pairing.token)", forHTTPHeaderField: "Authorization")
        let socket = URLSession.shared.webSocketTask(with: request)
        socket.maximumMessageSize = Wire.maxMessage
        socket.resume()
        self.socket = socket
        let watchdog = Task { [weak socket] in await Self.watch(socket) }
        defer {
            watchdog.cancel()
            socket.cancel()
            waiting.values.forEach { $0.resume(returning: (nil, "Lost the connection to \(displayName).")) }
            waiting = [:]
        }
        var heard = false
        while true {
            do {
                let received = try await socket.receive()
                if !heard {
                    heard = true
                    link = .online
                    send(.hello(version: Wire.version, device: device))
                    for (log, stream) in streams where stream.isOpen { Task { await follow(log, stream) } }
                }
                let data = switch received {
                case .string(let text): Data(text.utf8)
                case .data(let data): data
                @unknown default: Data()
                }
                // Whatever this version doesn't know is skipped.
                if let message = Wire.decode(ServerMessage.self, from: data) { await handle(map.mapIn(message)) }
            } catch {
                guard self.socket === socket else { return heard } // Replaced by a newer one, or disconnected.
                link = (socket.response as? HTTPURLResponse)?.statusCode == 401 ? .refused : .offline
                if !heard { failure = error.localizedDescription }
                return heard
            }
        }
    }

    /// A phone on a train can lose the Mac without anything saying so.
    private static func watch(_ socket: URLSessionWebSocketTask?) async {
        let answered = Flag()
        while (try? await Task.sleep(for: .seconds(15))) != nil, let socket {
            guard answered.take() else { return socket.cancel(with: .goingAway, reason: nil) }
            socket.sendPing { error in if error == nil { answered.set() } }
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = true
        func set() { lock.withLock { value = true } }
        func take() -> Bool { lock.withLock { defer { value = false }; return value } }
    }

    private func handle(_ message: ServerMessage) async {
        switch message {
        case .hello(_, let machine, let name):
            self.machine = machine
            self.name = name
        case .reply(let id, let result, let error):
            waiting.removeValue(forKey: id)?.resume(returning: (result, error))
        case .log(let log, let offset, let data):
            await streams[log]?.received(data, at: offset)
        case .snapshot(let snapshot):
            let old = Dictionary(state.tasks.map { ($0.id, $0.status) }, uniquingKeysWith: { $1 })
            state.apply(message)
            // Changed while it was away.
            if hasState { for task in snapshot.tasks where old[task.id] != task.status { onTaskChanged?(old[task.id], task) } }
            hasState = true
        case .task(let task):
            let old = self.task(task.id)?.status
            state.apply(message)
            onTaskChanged?(old, task)
        default:
            state.apply(message)
        }
    }

    private func send(_ message: ClientMessage) {
        socket?.send(.string(String(decoding: Wire.encode(message), as: UTF8.self))) { _ in }
    }

    // MARK: Commands

    /// Sends the command (task IDs mapped back to the Mac's) and waits for its answer: a result, or why there is none.
    public func perform(_ command: RemoteCommand) async -> (RemoteResult?, String?) {
        guard link == .online else { return (nil, "\(displayName) is offline.") }
        let id = nextID
        nextID += 1
        return await withCheckedContinuation { continuation in
            waiting[id] = continuation
            send(.command(CommandRequest(id: id, command: map.mapOut(command))))
        }
    }

    /// Whether what the command is about is on this Mac.
    public func owns(_ command: RemoteCommand) -> Bool {
        switch command.subject {
        case .task(let id), .log(.task(let id)): task(id) != nil
        case .project(let id): state.projects.contains { $0.id == id }
        case .schedule(let id): state.schedules?.contains { $0.id == id } == true || state.scheduleDraft?.id == id
        case .plan(let id): state.plans?.contains { $0.id == id } == true
        case .log(.chat(let id)): state.chats.contains { $0.id == id }
        }
    }

    /// Saves a file on the Mac. Its path there goes in a prompt's `attachments`.
    public func upload(_ data: Data, name: String) async throws -> String {
        var request = URLRequest(url: pairing.url(path: Wire.attachmentsPath, query: [.init(name: "name", value: name)]))
        request.httpMethod = "POST"
        request.setValue("Bearer \(pairing.token)", forHTTPHeaderField: "Authorization")
        let (body, response) = try await URLSession.shared.upload(for: request, from: data)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let uploaded = Wire.decode(AttachmentUploaded.self, from: body) else {
            throw URLError(.badServerResponse)
        }
        return uploaded.path
    }

    /// A file the Mac serves at `path` (`Wire.attachmentsPath`, `Wire.screenshotsPath`), by name. nil if it doesn't.
    public func download(path: String, name: String) async -> Data? {
        var request = URLRequest(url: pairing.url(path: path, query: [.init(name: "name", value: name)]))
        request.setValue("Bearer \(pairing.token)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    /// Up to `length` bytes of the log from `offset`; empty past its end, or if it can't be had.
    public func logBytes(_ log: AgentLog, from offset: UInt64, length: Int) async -> Data {
        guard case .logBytes(_, let data)? = await perform(.logBytes(log: log, before: offset + UInt64(length), length: length)).0 else {
            return Data()
        }
        return data
    }

    // MARK: Queries

    public func task(_ id: Int) -> TaskItem? { state.tasks.first { $0.id == id } }

    /// The task's dev server, while it runs, where this Mac shares it.
    public func previewURL(_ task: TaskItem) -> URL? {
        guard let port = task.port, task.serverPID != nil else { return nil }
        return pairing.preview(port: port)
    }

    // MARK: Transcripts

    /// Starts following the log, from where it last got to. Kept for next time: the parser holds the conversation.
    /// `fromEnd`: the first time, only its last part (`LogStream.window`), as a long chat's log is tens of megabytes
    /// to fetch and read before showing the newest reply. `loadEarlier` reads back from there.
    public func openLog(_ log: AgentLog, agent: AgentKind, fromEnd: Bool = false) -> LogStream {
        let stream = streams[log] ?? LogStream(agent: agent, fromEnd: fromEnd)
        streams[log] = stream
        stream.isOpen = true
        if link == .online { Task { await follow(log, stream) } }
        return stream
    }

    private func follow(_ log: AgentLog, _ stream: LogStream) async {
        if !stream.isLoaded {
            guard !stream.isFetching else { return } // Its fetch subscribes when done.
            stream.isFetching = true
            defer { stream.isFetching = false }
            let reply = await perform(.logBytes(log: log, before: nil, length: LogStream.window)).0
            if case .logBytes(let start, let data)? = reply {
                await stream.began(at: start, with: data)
            } else if link == .online {
                stream.began() // A Mac from before `logBytes`: the whole log, as before.
            } else {
                return // Tried again on reconnecting.
            }
        }
        if stream.isOpen, link == .online { send(.subscribe(log: map.mapOut(log), from: stream.offset)) }
    }

    /// The window before what the stream has, if there is one.
    public func loadEarlier(_ log: AgentLog) async {
        guard let stream = streams[log], stream.isLoaded, stream.start > 0, !stream.isFetching else { return }
        stream.isFetching = true
        defer { stream.isFetching = false }
        if case .logBytes(let start, let data)? = await perform(.logBytes(log: log, before: stream.start, length: LogStream.window)).0 {
            await stream.prepend(data, at: start)
        }
    }

    public func closeLog(_ log: AgentLog) {
        streams[log]?.isOpen = false
        if link == .online { send(.unsubscribe(log: map.mapOut(log))) }
    }
}

/// A log coming in from a Mac, read as a conversation with the same parser the Mac uses.
@MainActor
@Observable
public final class LogStream {
    /// What a chat shows first, and loads more of at a time: a few turns of a Claude Code log.
    public static let window = 1 << 20

    public private(set) var turns: [TranscriptTurn] = []
    /// What it has of the log arrived: until then `turns` would show a part of it, or nothing.
    public private(set) var isLoaded: Bool
    /// Where what it has of the log starts. Above 0: there's more before it.
    public private(set) var start: UInt64 = 0
    @ObservationIgnored fileprivate var isOpen = false
    @ObservationIgnored fileprivate var isFetching = false
    @ObservationIgnored fileprivate private(set) var offset: UInt64 = 0
    @ObservationIgnored private var shown = 0
    @ObservationIgnored private var isFromStart = false
    @ObservationIgnored private let parser: Parser

    /// Off the main thread: a long log is a lot of JSON. Each answer is numbered, so a late one doesn't replace a newer.
    private actor Parser {
        private let agent: AgentKind
        private var parser: TranscriptParser
        private var count = 0
        /// The log from where it started reading it, to read again with what comes before. nil: from its start.
        private var kept: Data?

        init(agent: AgentKind) {
            self.agent = agent
            parser = TranscriptParser(agent: agent)
        }

        func feed(_ data: Data) -> (Int, [TranscriptTurn])? {
            kept?.append(data)
            guard parser.feed(data) else { return nil }
            count += 1
            return (count, parser.turns)
        }

        /// Reads it all again, `earlier` first, from `start`.
        /// ponytail: reads everything it has again each time; a parser that can start earlier if scrolling far back is slow.
        func prepend(_ earlier: Data, at start: UInt64) -> (Int, [TranscriptTurn]) {
            let all = earlier + (kept ?? Data())
            kept = all
            parser = TranscriptParser(agent: agent)
            // Cut inside a line: what's before the first newline is half of it.
            let whole = start == 0 ? all : all.firstIndex(of: 0x0A).map { Data(all[($0 + 1)...]) } ?? Data()
            _ = parser.feed(whole)
            count += 1
            return (count, parser.turns)
        }
    }

    fileprivate init(agent: AgentKind, fromEnd: Bool) {
        parser = Parser(agent: agent)
        isLoaded = !fromEnd
    }

    /// The log from its start, streamed whole by a Mac from before `logBytes`. Loaded once it has caught up: a chunk
    /// shorter than the Mac's (`received`), or nothing new for a second (an empty log, or one ending on a chunk's end).
    /// Until then the chat would show its prompts alone, then jump about as the rest arrives.
    fileprivate func began() {
        isFromStart = true
        Task { [weak self] in
            var last = UInt64.max
            while let self, !self.isLoaded, self.offset != last {
                last = self.offset
                try? await Task.sleep(for: .seconds(1))
            }
            self?.isLoaded = true
        }
    }

    /// Its last part, from `start`.
    fileprivate func began(at start: UInt64, with data: Data) async {
        offset = start + UInt64(data.count)
        await prepend(data, at: start)
        isLoaded = true
    }

    fileprivate func prepend(_ data: Data, at start: UInt64) async {
        show(await parser.prepend(data, at: start))
        self.start = start
    }

    fileprivate func received(_ data: Data, at start: UInt64) async {
        // Left over from before a reconnect, or already seen.
        guard start == offset else { return }
        offset += UInt64(data.count)
        if let new = await parser.feed(data) { show(new) }
        // The Mac's `RemoteServer.logChunk`: it sends less only at the log's end.
        if isFromStart, data.count < 256 << 10 { isLoaded = true }
    }

    private func show(_ new: (Int, [TranscriptTurn])) {
        guard new.0 > shown else { return }
        shown = new.0
        turns = new.1.filter { !$0.blocks.isEmpty || !$0.promptIDs.isEmpty || $0.text != nil }
    }
}
