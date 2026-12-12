import Foundation

/// Reads one agent log as a conversation, off the main thread. The first `update` parses the whole log;
/// later ones only what was appended since.
public actor TranscriptReader {
    private static let chunk = 1_000_000

    /// Up to `length` bytes of the log from an offset: from this Mac's store, or from another Mac.
    private let read: @Sendable (UInt64, Int) async -> Data
    private var parser: TranscriptParser
    private var offset: UInt64 = 0

    init(log: AgentLog, store: StateStoring, agent: AgentKind) {
        self.init(log: log, agent: agent) { await store.logBytes(log, from: $0, length: $1) }
    }

    init(log: AgentLog, agent: AgentKind, read: @escaping @Sendable (UInt64, Int) async -> Data) {
        self.read = read
        self.parser = TranscriptParser(agent: agent)
    }

    /// The turns so far, with nothing to show for turns that have nothing yet. nil if nothing changed.
    public func update() async -> [TranscriptTurn]? {
        var changed = false
        while true {
            let data = await read(offset, Self.chunk)
            if data.isEmpty { break }
            offset += UInt64(data.count)
            if parser.feed(data) { changed = true }
            if data.count < Self.chunk { break }
        }
        return changed ? parser.turns : nil
    }

    /// A step's whole output, which only its preview is kept of.
    public func fullOutput(of step: TranscriptStep) async -> String {
        guard let range = step.outputRange else { return step.preview }
        let data = await read(range.lowerBound, Int(range.count))
        return Transcript.output(ofStep: step.id, line: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines))?
            .trimmingCharacters(in: .newlines) ?? step.preview
    }
}
