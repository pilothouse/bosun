import Foundation

/// What a pane's Claude Code session has been doing, as far as the tile needs (#137): its latest tool
/// calls, context size and call count, plus where the next poll should resume reading the transcript.
/// A pure value — `applying` folds one poll into it.
public struct AgentActivity: Equatable, Sendable {
    /// How many recent tool calls the tooltip lists.
    public static let recentLimit = 5

    /// The Claude session the activity belongs to; nil when no tagged Claude process runs in the pane.
    public private(set) var sessionId: String?
    /// The transcript byte the next poll starts at; -1 means "read the tail".
    public private(set) var offset: Int
    /// Whether `offset` sits at the start of a line. False after a tail read or a skipped giant line, so
    /// the next chunk's first (partial) line is dropped instead of parsed.
    public private(set) var atLineStart: Bool
    /// Newest last.
    public private(set) var recentTools: [AgentToolCall]
    public private(set) var toolCalls: Int
    /// True once part of the transcript was never read — a first read that started at the tail, or a gap
    /// over the cap between polls — so `toolCalls` is a lower bound ("37+ tool calls").
    public private(set) var countIsPartial: Bool
    public private(set) var contextTokens: Int?

    public static let none = AgentActivity(sessionId: nil, offset: -1, atLineStart: false,
                                           recentTools: [], toolCalls: 0, countIsPartial: false, contextTokens: nil)

    init(sessionId: String?, offset: Int, atLineStart: Bool, recentTools: [AgentToolCall],
         toolCalls: Int, countIsPartial: Bool, contextTokens: Int?) {
        self.sessionId = sessionId
        self.offset = offset
        self.atLineStart = atLineStart
        self.recentTools = recentTools
        self.toolCalls = toolCalls
        self.countIsPartial = countIsPartial
        self.contextTokens = contextTokens
    }

    /// This activity after `poll`. No session → `.none`. A different session starts over. A chunk is read
    /// up to its last complete line; a trailing partial line is left for the next poll. A chunk that is
    /// full and still holds no line start (one line bigger than the cap, e.g. a huge tool result) is
    /// skipped, so the offset can't get stuck on it.
    public func applying(_ poll: AgentTapPoll) -> AgentActivity {
        guard let session = poll.sessionId else { return .none }
        var next = session == sessionId ? self : AgentActivity.none
        next.sessionId = session
        guard let chunk = poll.chunk else { return next }
        // In place: a chunk is up to 256 KB and mostly lines nobody parses (#156).
        chunk.bytes.withUnsafeBytes { next.fold(chunk, bytes: $0) }
        return next
    }

    /// Fold `chunk`, whose bytes are `bytes`, into this activity of the same session.
    private mutating func fold(_ chunk: AgentTapPoll.Chunk, bytes: UnsafeRawBufferPointer) {
        let full = chunk.end - chunk.start >= AgentTap.chunkCap
        // Where the first whole line begins. A chunk that doesn't resume exactly where the last one
        // stopped (a tail read, a new session, a skipped line) starts mid-line unless it starts the file.
        var lineStart = 0
        let resumes = chunk.start == offset && atLineStart
        // Bytes before this chunk that no poll read: the count can only be a lower bound from here.
        if chunk.start > max(offset, 0) { countIsPartial = true }
        if !resumes && chunk.start > 0 {
            guard let newline = Self.firstNewline(in: bytes, from: 0) else {
                offset = full ? chunk.end : chunk.start
                atLineStart = false
                if full { countIsPartial = true }
                return
            }
            lineStart = newline + 1
        }
        guard let lastNewline = Self.lastNewline(in: bytes, from: lineStart) else {
            let oversized = full && lineStart == 0
            offset = oversized ? chunk.end : chunk.start + lineStart
            atLineStart = !oversized
            if oversized { countIsPartial = true }   // the skipped line may hold a tool call
            return
        }
        var start = lineStart
        while let end = Self.firstNewline(in: bytes, from: start), end <= lastNewline {
            for event in ClaudeTranscript.events(inLine: UnsafeRawBufferPointer(rebasing: bytes[start..<end])) {
                record(event)
            }
            start = end + 1
        }
        offset = chunk.start + lastNewline + 1
        atLineStart = true
    }

    private static func firstNewline(in bytes: UnsafeRawBufferPointer, from start: Int) -> Int? {
        guard let base = bytes.baseAddress, start < bytes.count,
              let found = memchr(base + start, 0x0A, bytes.count - start) else { return nil }
        return base.distance(to: UnsafeRawPointer(found))
    }

    private static func lastNewline(in bytes: UnsafeRawBufferPointer, from start: Int) -> Int? {
        var index = bytes.count - 1
        while index >= start {
            if bytes[index] == 0x0A { return index }
            index -= 1
        }
        return nil
    }

    private mutating func record(_ event: ClaudeTranscriptEvent) {
        switch event {
        case let .toolUse(call):
            toolCalls += 1
            recentTools.append(call)
            if recentTools.count > Self.recentLimit { recentTools.removeFirst(recentTools.count - Self.recentLimit) }
        case let .contextTokens(count):
            contextTokens = count
        }
    }

    /// The tile header's text after the title: the latest tool call ("Edit SSHCommand.swift"), or nil.
    public var label: String? {
        recentTools.last.map(Self.describe)
    }

    /// The header's hover text: recent tool calls, newest first, then context size and call count.
    public var tooltip: String? {
        guard sessionId != nil, !recentTools.isEmpty || contextTokens != nil else { return nil }
        var lines = recentTools.reversed().map(Self.describe)
        var totals: [String] = []
        if let contextTokens { totals.append("context \(Self.compact(contextTokens)) tokens") }
        let count = countIsPartial ? "\(toolCalls)+" : "\(toolCalls)"
        totals.append(toolCalls == 1 && !countIsPartial ? "1 tool call" : "\(count) tool calls")
        lines.append(totals.joined(separator: " · "))
        return lines.joined(separator: "\n")
    }

    static func describe(_ call: AgentToolCall) -> String {
        call.target.map { "\(call.name) \($0)" } ?? call.name
    }

    /// 950 → "950", 84_312 → "84k", 1_250_000 → "1.3M".
    static func compact(_ count: Int) -> String {
        switch count {
        case ..<1000: return "\(count)"
        case ..<1_000_000: return "\(Int((Double(count) / 1000).rounded()))k"
        default: return String(format: "%.1fM", (Double(count) / 100_000).rounded() / 10)
        }
    }
}

/// How soon a pane is polled again (#137): quickly while its transcript grows, slower when it's idle,
/// slowest when no Claude session runs there or the poll failed. An SSH pane whose control socket isn't
/// up yet (still authenticating, or reconnecting) is looked at again soon, without running anything.
public enum AgentTapSchedule {
    public enum Outcome: Equatable, Sendable {
        case grew, idle, noSession, failed, notConnected
    }

    public static func delay(after outcome: Outcome) -> TimeInterval {
        switch outcome {
        case .notConnected: return 3
        case .grew: return 2
        case .idle: return 5
        case .noSession, .failed: return 15
        }
    }

    /// Classify a poll by comparing the activity before and after it.
    public static func outcome(before: AgentActivity, after: AgentActivity) -> Outcome {
        guard after.sessionId != nil else { return .noSession }
        return after.sessionId != before.sessionId || after.offset != before.offset ? .grew : .idle
    }
}
