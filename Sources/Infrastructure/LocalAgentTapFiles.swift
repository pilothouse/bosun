import Application
import Domain
import Foundation

// Polls run only on macOS; the phone client reads no local sessions.
#if os(macOS)

/// `AgentTapFiles` over this Mac's file system (#156): a local pane's known Claude Code process is
/// checked with `kill(pid, 0)` and its session file, and its transcript is read from the last offset —
/// a stat and one seek, no process launched. What it reads is exactly what the poll script would print
/// (`AgentTap.chunkStart`), so a pane can switch between the two any time.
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
        // `kill(0)` and `kill(-1)` would test whole process groups.
        guard claude.pid > 1, kill(claude.pid, 0) == 0,
              let sessionFile = Self.contents(of: "\(claude.configDirectory)/sessions/\(claude.pid).json",
                                              limit: AgentTap.sessionFileCap),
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

    private static func contents(of path: String, limit: Int) -> Data? {
        guard let handle = open(path) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: limit)
    }

    /// Opened close-on-exec, like the poll's pipes: a terminal shell started meanwhile must not inherit it.
    private static func open(_ path: String) -> FileHandle? {
        let descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        return descriptor >= 0 ? FileHandle(fileDescriptor: descriptor, closeOnDealloc: true) : nil
    }
}
#endif
