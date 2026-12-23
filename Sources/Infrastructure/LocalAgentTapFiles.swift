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
/// The process must have started before its session file was last written: Claude Code writes the file
/// itself, so a file older than the process was left by an earlier one whose pid it was given.
///
/// Reads run on a serial queue of their own, never on the shared pools (#146): a read stuck on a hung
/// disk parks that one thread, not the app's. Transcript bytes are handed back for folding and dropped;
/// all that is kept here is each session's transcript path.
public final class LocalAgentTapFiles: AgentTapFiles, @unchecked Sendable {
    private let queue = DispatchQueue(label: "bosun.agent-tap.files", qos: .utility)
    /// The transcript found for "<config dir>\n<session id>". Touched only on `queue`.
    private var transcripts: [String: String] = [:]
    /// Past this many sessions the paths are looked up afresh; a pane keeps one session at a time.
    private static let rememberedSessions = 64

    public init() {}

    public func read(_ claude: ClaudeProcess, sessionId: String?, offset: Int) async -> AgentTapPoll? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.readNow(claude, sessionId: sessionId, offset: offset)) }
        }
    }

    private func readNow(_ claude: ClaudeProcess, sessionId: String?, offset: Int) -> AgentTapPoll? {
        guard claude.pid > 1, let started = Self.startTime(of: claude.pid),
              let handle = Self.open("\(claude.configDirectory)/sessions/\(claude.pid).json") else { return nil }
        defer { try? handle.close() }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0,
              Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9 >= started - Self.clockSlack,
              let sessionFile = try? handle.read(upToCount: AgentTap.sessionFileCap),
              let session = AgentTap.sessionId(inSessionFile: sessionFile) else { return nil }
        guard let path = transcript(in: claude.configDirectory, session: session),
              let handle = Self.open(path) else {
            return AgentTapPoll(sessionId: session, chunk: nil)
        }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return AgentTapPoll(sessionId: session, chunk: nil) }
        let size = Int(end)
        let start = AgentTap.chunkStart(size: size, offset: offset, sameSession: session == sessionId)
        var bytes = Data()
        if size > start {
            guard (try? handle.seek(toOffset: UInt64(start))) != nil,
                  let read = try? handle.read(upToCount: size - start) else { return nil }
            bytes = read
        }
        return AgentTapPoll(sessionId: session, chunk: .init(start: start, end: start + bytes.count, bytes: bytes))
    }

    /// The newest `<dir>/projects/*/<session>.jsonl`, remembered until it disappears.
    private func transcript(in directory: String, session: String) -> String? {
        let key = directory + "\n" + session
        if let known = transcripts[key], FileManager.default.fileExists(atPath: known) { return known }
        let projects = directory + "/projects"
        var newest: (path: String, modified: Date)?
        for name in (try? FileManager.default.contentsOfDirectory(atPath: projects)) ?? [] {
            let path = "\(projects)/\(name)/\(session).jsonl"
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let modified = attributes[.modificationDate] as? Date else { continue }
            if newest.map({ modified > $0.modified }) ?? true { newest = (path, modified) }
        }
        if transcripts.count >= Self.rememberedSessions { transcripts.removeAll() }
        transcripts[key] = newest?.path
        return newest?.path
    }

    /// How far a session file's time may trail its process's start: the two come from one clock, but a
    /// clock step between them shouldn't make a live Claude look like a stale one.
    private static let clockSlack: Double = 1

    /// When `pid` started (seconds since 1970), from the kernel; nil when no such process runs.
    private static func startTime(of pid: Int32) -> Double? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Double(start.tv_sec) + Double(start.tv_usec) / 1e6
    }

    /// Opened close-on-exec, like the poll's pipes: a terminal shell started meanwhile must not inherit it.
    private static func open(_ path: String) -> FileHandle? {
        let descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        return descriptor >= 0 ? FileHandle(fileDescriptor: descriptor, closeOnDealloc: true) : nil
    }
}
#endif
