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

/// The Claude Code process a poll found in a pane (#156): its pid and the config folder it registered
/// in (`<configDirectory>/sessions/<pid>.json`), as the polled host names them. The next poll checks
/// this process first instead of searching every process again.
public struct ClaudeProcess: Equatable, Sendable {
    public let pid: Int32
    public let configDirectory: String
    /// Found below the pane a tagged tmux client shows (#144): the client may show another pane any
    /// time, so the process is trusted for less long (`AgentTapSchedule.tmuxRescanInterval`).
    public let throughTmux: Bool
    /// When the process started, as the polled host tells it (opaque; nil when it can't). A later process
    /// given the same pid started at another time, so the check of a known process compares it.
    public let started: String?

    public init(pid: Int32, configDirectory: String, throughTmux: Bool = false, started: String? = nil) {
        self.pid = pid
        self.configDirectory = configDirectory
        self.throughTmux = throughTmux
        self.started = started
    }
}

/// One pane's answer in a poll's output: what it saw, and which Claude Code process it saw it in.
public struct AgentTapReport: Equatable, Sendable {
    public let poll: AgentTapPoll
    /// Nil when no session runs in the pane, or the output didn't name the process.
    public let claude: ClaudeProcess?

    public init(poll: AgentTapPoll, claude: ClaudeProcess?) {
        self.poll = poll
        self.claude = claude
    }
}

/// What one pane asks of a poll: where the last poll stopped, and the Claude Code process it found (#156).
public struct AgentTapQuery: Equatable, Sendable {
    public let pane: UUID
    /// The session the last poll read, or nil; with `offset` -1 the poll reads the transcript's tail.
    public let sessionId: String?
    public let offset: Int
    /// Checked first, without listing any process; nil makes the poll search from scratch.
    public let claude: ClaudeProcess?

    public init(pane: UUID, sessionId: String?, offset: Int, claude: ClaudeProcess?) {
        self.pane = pane
        self.sessionId = sessionId
        self.offset = offset
        self.claude = claude
    }
}

/// The agentless side channel of #137 (Phase A): a small read-only POSIX `sh` script (`script`) that
/// finds the Claude Code process started in a given pane and prints its transcript since the last offset.
///
/// How a pane is found: every pane's environment carries `LC_BOSUN_PANE=<pane id>`, inherited by
/// whatever runs in it. The script lists the tagged processes in one pass (one `grep` over
/// `/proc/*/environ` on Linux, one `ps -E -A` on macOS), then keeps those Claude Code registered as
/// `<config>/sessions/<pid>.json` (sessionId, cwd, …) — newest wins. `<config>` is
/// `$CLAUDE_CONFIG_DIR` or `~/.claude`, and failing those the `CLAUDE_CONFIG_DIR` in the tagged
/// process's own environment (a remote poll doesn't run the user's rc files). The transcript is
/// `<config>/projects/*/<sessionId>.jsonl`. Both are Claude Code's internal files, not an API:
/// everything that knows their shape lives here and in `ClaudeTranscript`.
///
/// tmux (#144): when the tag is on a tmux client, Claude runs under the tmux server, not under the tab,
/// so the script asks each of the user's tmux servers (`${TMUX_TMPDIR:-/tmp}/tmux-<uid>/*`) which
/// session and pane that client shows, and looks for Claude below the active pane first, then below any
/// pane of the session. It never falls back to the plain tag search then: a server started by a tagged
/// client copies that tab's tag into every later session.
///
/// A found process is checked first on the next poll (#156): while it still runs and is still
/// registered, the search — `ps` over every process, tmux — is skipped. One run can answer several
/// panes of the same host, listing the processes once.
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

    /// The biggest session file a poll passes on; Claude Code's are a few hundred bytes.
    public static let sessionFileCap = 65_536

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
        invocation(target: target, queries: [AgentTapQuery(pane: pane, sessionId: sessionId, offset: offset,
                                                           claude: nil)])
    }

    /// The process to launch for one poll of several panes of the same host (#156); its output holds
    /// one report per query, in order (`reports`).
    public static func invocation(target: AgentTapTarget, queries: [AgentTapQuery]) -> AgentTapInvocation {
        let args = queries.flatMap(arguments)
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

    /// One pane's script arguments: `[pid=<pid>@<started>] <pane id> <session id or -> <offset or -1>`.
    /// Every value is digits, the UUID alphabet or `safeStarted`'s, so it passes a remote shell as is. A
    /// process without a usable start is not named: the script couldn't tell it from a later one.
    static func arguments(_ query: AgentTapQuery) -> [String] {
        var hint: [String] = []
        if let claude = query.claude, claude.pid > 1, let started = safeStarted(claude.started), started != "-" {
            hint = ["pid=\(claude.pid)@\(started)"]
        }
        return hint + [paneTagValue(query.pane), safeSessionId(query.sessionId) ?? "-", String(max(query.offset, -1))]
    }

    /// A start time fit to pass as a remote shell argument, or nil: 1–64 characters of letters, digits
    /// and `:._-` (`/proc/<pid>/stat`'s clock ticks, or `ps -o lstart` with `_` for spaces).
    static func safeStarted(_ started: String?) -> String? {
        guard let started, (1...64).contains(started.count),
              started.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || ":._-".unicodeScalars.contains($0)) })
        else { return nil }
        return started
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

    /// The session id in a Claude Code session file (`sessions/<pid>.json`), or nil when it has none fit
    /// to use (`safeSessionId`).
    public static func sessionId(inSessionFile data: Data) -> String? {
        safeSessionId(try? JSONDecoder().decode(SessionFile.self, from: data).sessionId)
    }

    /// Where a read of a transcript of `size` bytes starts, given where the last poll stopped (#156):
    /// at `offset` when the read continues the same session inside the file, else at the tail; never
    /// more than `chunkCap` bytes before the end. The script applies the same rule in `sh`.
    public static func chunkStart(size: Int, offset: Int, sameSession: Bool) -> Int {
        var start = offset
        if !sameSession || start < 0 || start > size { start = size - chunkCap }
        if size - start > chunkCap { start = size - chunkCap }
        return max(start, 0)
    }

    // MARK: Output

    /// Parse a poll's output. Nil when it's malformed or the end marker is missing (a timed-out or
    /// failed poll), so a half-read never counts as "no session".
    public static func parse(_ output: Data) -> AgentTapPoll? {
        var rest = output[...]
        guard let header = readLine(&rest), isHeader(header, bareAllowed: true) else { return nil }
        return body(&rest)?.poll
    }

    /// Parse the output of a poll of several panes: one report per pane, in order (#156). Each pane's block
    /// is found by its header, which names the pane (`BOSUN-TAP 1 <pane id>`); a header without an id
    /// answers only a poll of one pane. A block that is malformed, cut off or missing is nil for its own
    /// pane only: a session file caught mid-write never blanks the other panes of the run. A whole block's
    /// transcript is skipped by its length, never searched for a header; after a broken block the search
    /// resumes right after that block's header, so it does read through what the block printed (Claude
    /// Code transcripts are JSON lines, none of which is a header).
    public static func reports(_ output: Data, panes: [UUID]) -> [AgentTapReport?] {
        var rest = output[...]
        return panes.map { pane in
            guard let afterHeader = block(of: pane, in: rest, bareAllowed: panes.count == 1) else { return nil }
            rest = afterHeader
            return body(&rest)
        }
    }

    private static let blockHeader = "BOSUN-TAP 1"

    /// A block header: `BOSUN-TAP 1 <pane id>`, or a bare `BOSUN-TAP 1` where `bareAllowed`.
    private static func isHeader(_ line: String, bareAllowed: Bool) -> Bool {
        if line == blockHeader { return bareAllowed }
        guard line.hasPrefix(blockHeader + " ") else { return false }
        return UUID(uuidString: String(line.dropFirst(blockHeader.count + 1))) != nil
    }

    /// The bytes after the first header of `pane`'s block in `data` (or of a bare header, where
    /// `bareAllowed`), or nil when there is none.
    private static func block(of pane: UUID, in data: Data.SubSequence, bareAllowed: Bool) -> Data.SubSequence? {
        let named = blockHeader + " " + paneTagValue(pane)
        var rest = data
        while let line = readLine(&rest) {
            if line == named || bareAllowed && line == blockHeader { return rest }
        }
        return nil
    }

    /// One pane's block after its header: `session <session file as one line>` (or `session -`),
    /// optionally `claude <pid> <pane|tmux|known> <started|-> <config dir>`, optionally `chunk <start> <end>` + exactly
    /// `end - start` transcript bytes + a newline, then `BOSUN-TAP END`.
    ///
    /// A whole block — its chunk ends exactly where `BOSUN-TAP END` follows — leaves `rest` after it. A
    /// broken one leaves `rest` where the block began: a chunk's length can be wrong (the transcript shrank
    /// between `wc` and `tail`), and skipping by it would run into the next panes' blocks.
    private static func body(_ rest: inout Data.SubSequence) -> AgentTapReport? {
        var data = rest
        guard let sessionLine = readLine(&data), sessionLine.hasPrefix("session ") else { return nil }
        let sessionJSON = String(sessionLine.dropFirst("session ".count))
        guard sessionJSON != "-" else {
            guard readLine(&data) == "BOSUN-TAP END" else { return nil }
            rest = data
            return AgentTapReport(poll: AgentTapPoll(sessionId: nil, chunk: nil), claude: nil)
        }
        guard let sessionId = sessionId(inSessionFile: Data(sessionJSON.utf8)), var next = readLine(&data) else {
            return nil
        }
        var claude: ClaudeProcess?
        if next.hasPrefix("claude ") {
            claude = claudeProcess(next)
            guard let line = readLine(&data) else { return nil }
            next = line
        }
        if next == "BOSUN-TAP END" {
            rest = data
            return AgentTapReport(poll: AgentTapPoll(sessionId: sessionId, chunk: nil), claude: claude)
        }
        let fields = next.split(separator: " ")
        guard fields.count == 3, fields[0] == "chunk", let start = Int(fields[1]), let end = Int(fields[2]),
              start >= 0, end >= start else { return nil }
        let bytes = Data(data.prefix(end - start))
        data = data.dropFirst(end - start)
        guard bytes.count == end - start, readLine(&data) == "", readLine(&data) == "BOSUN-TAP END" else { return nil }
        rest = data
        return AgentTapReport(poll: AgentTapPoll(sessionId: sessionId, chunk: .init(start: start, end: end, bytes: bytes)),
                              claude: claude)
    }

    /// `claude <pid> <how> <started|-> <config dir>`, where `how` is `pane` (found by the pane's tag),
    /// `tmux` (below the pane a tagged tmux client shows) or `known` (the process the poll was told about).
    /// Nil unless the pid is a real process's and the folder an absolute path; a start time outside
    /// `safeStarted`'s alphabet is dropped.
    private static func claudeProcess(_ line: String) -> ClaudeProcess? {
        let fields = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: false)
        guard fields.count == 5, let pid = Int32(fields[1]), pid > 1, ["pane", "tmux", "known"].contains(fields[2]),
              fields[4].hasPrefix("/"),
              !fields[4].unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return ClaudeProcess(pid: pid, configDirectory: String(fields[4]), throughTmux: fields[2] == "tmux",
                             started: fields[3] == "-" ? nil : safeStarted(String(fields[3])))
    }

    private static func readLine(_ data: inout Data.SubSequence) -> String? {
        guard let newline = data.firstIndex(of: 0x0A) else { return nil }
        let line = String(decoding: data[data.startIndex..<newline], as: UTF8.self)
        data = data[data.index(after: newline)...]
        return line
    }

    private struct SessionFile: Decodable { let sessionId: String }
}
