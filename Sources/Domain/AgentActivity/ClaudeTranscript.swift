import Foundation

/// One tool call as a tile shows it: the tool's name and a short target ("SSHCommand.swift",
/// "swift test", a search pattern), or nil when the tool has no obvious target.
public struct AgentToolCall: Equatable, Sendable {
    public let name: String
    public let target: String?

    public init(name: String, target: String?) {
        self.name = name
        self.target = target
    }
}

/// What a transcript line contributes to a tile.
public enum ClaudeTranscriptEvent: Equatable, Sendable {
    case toolUse(AgentToolCall)
    /// Tokens in the model's context for that turn: input + cache reads + cache writes.
    case contextTokens(Int)
}

/// Reads Claude Code's transcript JSONL (`projects/<cwd>/<sessionId>.jsonl`, #137). It is an internal
/// format with many line types; only main-thread `assistant` lines matter here — their `tool_use`
/// content blocks and `usage`. Everything else, including subagent (`isSidechain`) lines and lines that
/// aren't JSON, yields nothing.
///
/// The bytes come from a remote file, so every string that reaches the UI is clipped and stripped of
/// control characters. Raw transcript text is never kept.
public enum ClaudeTranscript {
    /// The longest target a tile header or tooltip gets, in characters (an ellipsis replaces the rest).
    static let maxTargetLength = 48

    /// What every `assistant` line holds, however its JSON is spaced: the string `"assistant"`. Inside
    /// another string (a tool result quoting it) the quotes are escaped, so those lines don't match.
    private static let assistantMarker = Array(#""assistant""#.utf8)

    /// `events(inLine:)` for a line inside a transcript chunk (#156). Most of a chunk is tool results, often
    /// tens of KB each: a line without the `"assistant"` string is skipped before it is copied or parsed;
    /// JSON decides the rest.
    static func events(inLine line: UnsafeRawBufferPointer) -> [ClaudeTranscriptEvent] {
        guard let base = line.baseAddress, contains(line, assistantMarker) else { return [] }
        return events(inLine: Data(bytes: base, count: line.count))
    }

    private static func contains(_ line: UnsafeRawBufferPointer, _ marker: [UInt8]) -> Bool {
        marker.withUnsafeBytes { memmem(line.baseAddress, line.count, $0.baseAddress, $0.count) != nil }
    }

    public static func events(inLine line: Data) -> [ClaudeTranscriptEvent] {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              object["type"] as? String == "assistant",
              object["isSidechain"] as? Bool != true,
              let message = object["message"] as? [String: Any] else { return [] }
        var events: [ClaudeTranscriptEvent] = []
        for block in message["content"] as? [[String: Any]] ?? [] where block["type"] as? String == "tool_use" {
            guard let name = block["name"] as? String, !name.isEmpty else { continue }
            let input = block["input"] as? [String: Any] ?? [:]
            events.append(.toolUse(AgentToolCall(name: clipped(name, max: 32), target: target(tool: name, input: input))))
        }
        if let usage = message["usage"] as? [String: Any] {
            let keys = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
            let total = keys.reduce(0) { $0 + ((usage[$1] as? NSNumber)?.intValue ?? 0) }
            if total > 0 { events.append(.contextTokens(total)) }
        }
        return events
    }

    /// The short thing a tool acts on. File tools show the file's name, shell and search tools the start
    /// of their command or pattern, web tools the host or query, subagents their description.
    static func target(tool: String, input: [String: Any]) -> String? {
        let raw: String?
        switch tool {
        case "Read", "Edit", "MultiEdit", "Write", "NotebookEdit":
            raw = (input["file_path"] as? String ?? input["notebook_path"] as? String)
                .map { ($0 as NSString).lastPathComponent }
        case "Bash":
            raw = (input["command"] as? String)?
                .split(whereSeparator: \.isNewline).first.map(String.init)
        case "Grep", "Glob":
            raw = input["pattern"] as? String
        case "Task", "Agent":
            raw = input["description"] as? String
        case "WebFetch":
            raw = (input["url"] as? String).flatMap { URL(string: $0)?.host }
        case "WebSearch":
            raw = input["query"] as? String
        default:
            raw = nil
        }
        guard let raw else { return nil }
        let text = clipped(raw, max: maxTargetLength)
        return text.isEmpty ? nil : text
    }

    /// `text` with control characters turned into spaces, trimmed, and cut to `max` characters.
    static func clipped(_ text: String, max: Int) -> String {
        let printable = String(text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : Character($0) })
            .trimmingCharacters(in: .whitespaces)
        guard printable.count > max else { return printable }
        return String(printable.prefix(max - 1)) + "…"
    }
}
