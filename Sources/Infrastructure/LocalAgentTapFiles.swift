import Application
import Domain
import Foundation

// Polls run only on macOS; the phone client reads no local sessions.
#if os(macOS)

/// `AgentTapFiles` over this Mac's file system (#156): a local pane's known Claude Code process is
/// checked against the kernel and its session file, and its transcript is read from the last offset —
/// a stat and one seek, no process launched. What it reads is exactly what the poll script would print
/// (`AgentTap.chunkStart`), so a pane can switch between the two any time.
///
/// A known process is the one a search found only while the kernel gives its pid the start `identify`
/// recorded: a pid given out again belongs to a later process, which started at another time, and its
/// session file is not this pane's. The kernel keeps a process's start as set when it was forked, so the
/// two reads agree to the microsecond. File times are not compared: a clock step, or a session file
/// restored with an old time, would turn a live Claude into a search every poll.
///
/// Reads run on a serial queue of their own, never on the shared pools (#146), and only ever touch
/// regular files: everything is opened non-blocking and checked with `fstat` before a byte is read, so
/// a FIFO or device where a session file or transcript should be is a miss, not a read that waits for a
/// writer. Symlinks are followed, as the script's `[ -f ]` does. Reads are bounded (`sessionFileCap`,
/// `chunkCap`). Transcript bytes are handed back for folding and dropped; all that is kept here is each
/// session's transcript path.
public final class LocalAgentTapFiles: AgentTapFiles, @unchecked Sendable {
    private let queue = DispatchQueue(label: "bosun.agent-tap.files", qos: .utility)
    /// The transcript found for "<config dir>\n<session id>". Touched only on `queue`.
    private var transcripts: [String: String] = [:]
    /// Past this many sessions the paths are looked up afresh; a pane keeps one session at a time.
    private static let rememberedSessions = 64

    public init() {}

    public func identify(_ claude: ClaudeProcess, sessionId: String) async -> ClaudeProcess? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: Self.identifyNow(claude, sessionId: sessionId)) }
        }
    }

    private static func identifyNow(_ claude: ClaudeProcess, sessionId: String) -> ClaudeProcess? {
        guard claude.pid > 1, let started = startTime(of: claude.pid),
              registeredSession(of: claude) == sessionId else { return nil }
        return ClaudeProcess(pid: claude.pid, configDirectory: claude.configDirectory,
                             throughTmux: claude.throughTmux, started: started)
    }

    public func read(_ claude: ClaudeProcess, sessionId: String?, offset: Int) async -> AgentTapPoll? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.readNow(claude, sessionId: sessionId, offset: offset)) }
        }
    }

    private func readNow(_ claude: ClaudeProcess, sessionId: String?, offset: Int) -> AgentTapPoll? {
        guard claude.pid > 1, let started = claude.started, started == Self.startTime(of: claude.pid),
              let session = Self.registeredSession(of: claude) else { return nil }
        guard let path = transcript(in: claude.configDirectory, session: session),
              let transcript = RegularFile(path: path) else {
            return AgentTapPoll(sessionId: session, chunk: nil)
        }
        let start = AgentTap.chunkStart(size: transcript.size, offset: offset, sameSession: session == sessionId)
        var bytes = Data()
        if transcript.size > start {
            guard let read = transcript.read(from: start, count: transcript.size - start) else { return nil }
            bytes = read
        }
        return AgentTapPoll(sessionId: session, chunk: .init(start: start, end: start + bytes.count, bytes: bytes))
    }

    /// The session `claude`'s session file (`<dir>/sessions/<pid>.json`) names, if it is a regular file.
    private static func registeredSession(of claude: ClaudeProcess) -> String? {
        guard let file = RegularFile(path: "\(claude.configDirectory)/sessions/\(claude.pid).json"),
              let contents = file.read(from: 0, count: AgentTap.sessionFileCap) else { return nil }
        return AgentTap.sessionId(inSessionFile: contents)
    }

    /// The newest `<dir>/projects/*/<session>.jsonl` that is a regular file (through symlinks), remembered
    /// until it disappears.
    private func transcript(in directory: String, session: String) -> String? {
        let key = directory + "\n" + session
        if let known = transcripts[key], FileManager.default.fileExists(atPath: known) { return known }
        let projects = directory + "/projects"
        var newest: (path: String, modified: Double)?
        for name in (try? FileManager.default.contentsOfDirectory(atPath: projects)) ?? [] {
            let path = "\(projects)/\(name)/\(session).jsonl"
            var info = stat()
            guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            let modified = Self.seconds(info.st_mtimespec)
            if newest.map({ modified > $0.modified }) ?? true { newest = (path, modified) }
        }
        if transcripts.count >= Self.rememberedSessions { transcripts.removeAll() }
        transcripts[key] = newest?.path
        return newest?.path
    }

    /// When `pid` started, from the kernel, as "<seconds since 1970>.<microseconds>"; nil when no such
    /// process runs — including one that exited and waits to be reaped (a zombie).
    private static func startTime(of pid: Int32) -> String? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid,
              Int32(info.kp_proc.p_stat) != SZOMB else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return String(format: "%ld.%06d", start.tv_sec, start.tv_usec)
    }

    private static func seconds(_ time: timespec) -> Double {
        Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    }
}

/// A regular file opened for reading — non-blocking and close-on-exec (a terminal shell started meanwhile
/// must not inherit it) — with its size from `fstat` on the open descriptor. Nil for anything
/// else: missing, a FIFO, a device, a directory.
private struct RegularFile {
    let size: Int
    private let handle: FileHandle

    init?(path: String) {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        self.handle = handle
        size = Int(info.st_size)
    }

    /// Up to `count` bytes from `offset`; nil when the read fails.
    func read(from offset: Int, count: Int) -> Data? {
        guard (try? handle.seek(toOffset: UInt64(offset))) != nil else { return nil }
        return try? handle.read(upToCount: count)
    }
}
#endif
