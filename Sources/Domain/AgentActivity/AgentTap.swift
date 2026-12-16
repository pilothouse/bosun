import Foundation

/// Where an agent-tap poll runs: on this Mac, or on an SSH pane's host through that pane's own
/// control socket (#137).
public enum AgentTapTarget: Equatable, Sendable {
    case local
    /// `controlPath` is the pane's ssh `ControlPath`; the poll joins that connection and nothing else.
    case ssh(controlPath: String)
}

/// One process launch, fully described: what to run, its arguments, environment overrides on top of
/// the app's own, and the bytes to feed its stdin. Built here so the exact command is a tested rule;
/// the adapter only executes it.
public struct AgentTapInvocation: Equatable, Sendable {
    public let executable: String
    public let arguments: [String]
    public let environment: [String: String]
    public let stdin: String

    public init(executable: String, arguments: [String], environment: [String: String], stdin: String) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.stdin = stdin
    }
}

/// What one poll saw: the Claude session running in the pane (nil when none carries the pane's tag)
/// and, when its transcript exists, a byte range of it.
public struct AgentTapPoll: Equatable, Sendable {
    public struct Chunk: Equatable, Sendable {
        /// Byte offsets into the transcript: `bytes` is `[start, end)`; `end` is the file size at read time.
        public let start: Int
        public let end: Int
        public let bytes: Data

        public init(start: Int, end: Int, bytes: Data) {
            self.start = start
            self.end = end
            self.bytes = bytes
        }
    }

    public let sessionId: String?
    public let chunk: Chunk?

    public init(sessionId: String?, chunk: Chunk?) {
        self.sessionId = sessionId
        self.chunk = chunk
    }
}

/// The agentless side channel of #137 (Phase A): a small read-only POSIX `sh` script that finds the
/// Claude Code process started in a given pane and prints its transcript since the last offset.
///
/// How a pane is found: every pane's environment carries `LC_BOSUN_PANE=<pane id>`, inherited by
/// whatever runs in it. Claude Code registers each running process in
/// `$CLAUDE_CONFIG_DIR/sessions/<pid>.json` (sessionId, cwd, …), so the script walks those files
/// newest first and keeps the first whose process environment has the tag (`/proc/<pid>/environ` on
/// Linux, `ps -E` on macOS). The transcript is `projects/*/<sessionId>.jsonl`. Both are Claude Code's
/// internal files, not an API: everything that knows their shape lives here and in `ClaudeTranscript`.
///
/// The script goes in on stdin (`sh -s`), so it needs no quoting or encoding and runs the same under
/// any remote login shell. It writes nothing and leaves no process behind.
public enum AgentTap {
    /// The environment variable that tags a pane. `LC_` because stock sshd on Debian, Ubuntu and
    /// macOS accepts `AcceptEnv LANG LC_*`, so `SendEnv` carries it to the remote shell with no
    /// server change. libc ignores `LC_` names it doesn't know.
    public static let paneTagVariable = "LC_BOSUN_PANE"

    /// The value a pane is tagged with: its id, exactly as the poll script receives it.
    public static func paneTagValue(_ pane: UUID) -> String { pane.uuidString }

    /// The most transcript bytes one poll returns. A first poll (or a new session) reads only the tail.
    public static let chunkCap = 262_144

    /// The longest `ControlPath` ssh can use. ssh binds `<path>.<16 random chars>` first and `sun_path`
    /// holds 104 bytes with its NUL, so a longer path makes ssh exit 255 — which the app would read as
    /// a dropped link and reconnect forever (#109). Too long → no sharing, no activity, ssh untouched.
    public static let maxControlPathBytes = 86

    /// A pane's control socket path in `directory`, or nil when it would be too long or the directory
    /// holds a character ssh would read specially: `%` (ssh expands `%` tokens in `ControlPath`), a
    /// double quote or backslash (ssh's own quoting, see `sshOptionValue`), or a control character.
    /// One socket per pane, named from the pane id, so the tab's own ssh is the master and nothing
    /// outlives it.
    public static func controlPath(directory: String, pane: UUID) -> String? {
        guard !directory.contains(where: { "%\"\\".contains($0) }),
              !directory.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        var base = directory
        while base.hasSuffix("/"), base.count > 1 { base.removeLast() }
        let name = String(pane.uuidString.lowercased().filter(\.isHexDigit).prefix(12))
        let path = base + "/" + name
        return path.utf8.count <= maxControlPathBytes ? path : nil
    }

    /// The process to launch for one poll of `pane`. `sessionId` and `offset` say where the last poll
    /// stopped; an unknown session or `-1` makes the script read the tail.
    public static func invocation(target: AgentTapTarget, pane: UUID, sessionId: String?,
                                  offset: Int) -> AgentTapInvocation {
        let args = [paneTagValue(pane), safeSessionId(sessionId) ?? "-", String(max(offset, -1))]
        switch target {
        case .local:
            return AgentTapInvocation(executable: "/bin/sh", arguments: ["-s", "--"] + args,
                                      environment: [:], stdin: script)
        case let .ssh(controlPath):
            return AgentTapInvocation(executable: "/usr/bin/ssh",
                                      arguments: pollOptions(controlPath: controlPath)
                                          + [pollDestination, (["/bin/sh", "-s", "--"] + args).joined(separator: " ")],
                                      environment: ["SHELL": "/bin/sh"], stdin: script)
        }
    }

    /// A path as an ssh `-o` value. ssh splits option values on whitespace itself — after the shell has
    /// already passed the argument whole — so a path with a space (`Application Support`) needs ssh's
    /// own double quotes. `controlPath` refuses paths with a `"` or `\`, so nothing inside needs escaping.
    public static func sshOptionValue(_ path: String) -> String {
        "\"\(path)\""
    }

    /// ssh options for a poll that can only ride the pane's existing connection:
    /// - `-F none`: the user's config (RemoteCommand, forwards, agent, SendEnv) never applies to a poll.
    /// - `ProxyCommand=/usr/bin/false`: if the socket is stale or gone, ssh's fallback to a direct
    ///   connection fails at once — no fresh login, no failed login for sshd to penalise. `SHELL=/bin/sh`
    ///   (in the environment) keeps that proxy launch from sourcing the user's zsh files.
    /// - `BatchMode=yes`: never prompt.
    static func pollOptions(controlPath: String) -> [String] {
        ["-F", "none",
         "-o", "ControlMaster=no",
         "-o", "ControlPath=\(sshOptionValue(controlPath))",
         "-o", "ProxyCommand=/usr/bin/false",
         "-o", "BatchMode=yes",
         "-o", "ConnectTimeout=5",
         "-T"]
    }

    /// The destination ssh needs syntactically. The master answers whatever name a mux client gives, so a
    /// fixed word keeps a synced (possibly hostile) hostname out of the argument list — a host starting
    /// with `-` would otherwise be read as an option.
    static let pollDestination = "bosun-pane"

    /// A session id fit to pass as a remote shell argument, or nil. It comes from a remote file, so
    /// only the UUID alphabet goes through.
    static func safeSessionId(_ id: String?) -> String? {
        guard let id, !id.isEmpty, id.count <= 64,
              id.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" })
        else { return nil }
        return id
    }

    /// Parse a poll's output. Nil when it's malformed or the end marker is missing (a timed-out or
    /// failed poll), so a half-read never counts as "no session".
    public static func parse(_ output: Data) -> AgentTapPoll? {
        var rest = output[...]
        guard readLine(&rest) == "BOSUN-TAP 1", let sessionLine = readLine(&rest),
              sessionLine.hasPrefix("session ") else { return nil }
        let sessionJSON = String(sessionLine.dropFirst("session ".count))
        guard sessionJSON != "-" else {
            return readLine(&rest) == "BOSUN-TAP END" ? AgentTapPoll(sessionId: nil, chunk: nil) : nil
        }
        guard let sessionId = safeSessionId(decodeSessionId(sessionJSON)) else { return nil }
        guard let next = readLine(&rest) else { return nil }
        if next == "BOSUN-TAP END" { return AgentTapPoll(sessionId: sessionId, chunk: nil) }
        let fields = next.split(separator: " ")
        guard fields.count == 3, fields[0] == "chunk", let start = Int(fields[1]), let end = Int(fields[2]),
              start >= 0, end >= start, rest.count >= end - start else { return nil }
        let bytes = Data(rest.prefix(end - start))
        rest = rest.dropFirst(end - start)
        guard readLine(&rest) == "", readLine(&rest) == "BOSUN-TAP END" else { return nil }
        return AgentTapPoll(sessionId: sessionId, chunk: .init(start: start, end: end, bytes: bytes))
    }

    private static func readLine(_ data: inout Data.SubSequence) -> String? {
        guard let newline = data.firstIndex(of: 0x0A) else { return nil }
        let line = String(decoding: data[data.startIndex..<newline], as: UTF8.self)
        data = data[data.index(after: newline)...]
        return line
    }

    private struct SessionFile: Decodable { let sessionId: String }

    private static func decodeSessionId(_ json: String) -> String? {
        try? JSONDecoder().decode(SessionFile.self, from: Data(json.utf8)).sessionId
    }

    /// The poll script. Arguments: `<pane id> <known session id or -> <offset or -1>`.
    /// Output: `BOSUN-TAP 1`, `session <session file as one line>` (or `session -`), then optionally
    /// `chunk <start> <end>` + exactly `end - start` transcript bytes + a newline, then `BOSUN-TAP END`.
    public static let script = """
    tag="\(paneTagVariable)=$1"; want="$2"; offset="$3"; cap=\(chunkCap)
    dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
    tagged_session() {
      ls -t "$dir/sessions" 2>/dev/null | while IFS= read -r f; do
        case "$f" in (*.json) ;; (*) continue ;; esac
        pid="${f%.json}"
        case "$pid" in (''|*[!0-9]*) continue ;; esac
        if [ -r "/proc/$pid/environ" ]; then
          tr '\\000' '\\n' < "/proc/$pid/environ" | grep -qxF "$tag" || continue
        else
          ps -E -p "$pid" -o command= 2>/dev/null | tr ' ' '\\n' | grep -qxF "$tag" || continue
        fi
        echo "$f"; break
      done
    }
    echo "BOSUN-TAP 1"
    name=$(tagged_session)
    if [ -z "$name" ]; then echo "session -"; echo "BOSUN-TAP END"; exit 0; fi
    file="$dir/sessions/$name"
    printf 'session %s\\n' "$(tr -d '\\n' < "$file" | head -c 65536)"
    sid=$(sed -n 's/.*"sessionId" *: *"\\([A-Za-z0-9-]*\\)".*/\\1/p' "$file" | head -n 1)
    t=""
    [ -n "$sid" ] && t=$(ls -t "$dir"/projects/*/"$sid.jsonl" 2>/dev/null | head -n 1)
    if [ -n "$t" ] && [ -f "$t" ]; then
      size=$(wc -c < "$t" | tr -d ' ')
      start="$offset"
      if [ "$sid" != "$want" ] || [ "$start" -lt 0 ] || [ "$start" -gt "$size" ]; then start=$((size - cap)); fi
      [ $((size - start)) -gt "$cap" ] && start=$((size - cap))
      [ "$start" -lt 0 ] && start=0
      echo "chunk $start $size"
      tail -c +$((start + 1)) "$t" | head -c $((size - start))
      echo
    fi
    echo "BOSUN-TAP END"

    """
}
