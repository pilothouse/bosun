import Application
import Domain
import Foundation

// `Process` exists only on macOS; on iOS there is no local git to run.
#if os(macOS)

/// `GitWorkspaceReader` over the `git` CLI: `symbolic-ref` for the attached branch (fails on a
/// detached HEAD) and `remote get-url origin` for the remote. The CLI understands worktrees, nested
/// folders, and `insteadOf` rewrites, so nothing here parses `.git` by hand.
///
/// Every prompt asks, so answers are remembered (#160): `rev-parse --git-path HEAD` once per folder
/// (it knows worktrees), then the branch is read again only when that HEAD file changes — git rewrites
/// it on every switch, so one `stat` per prompt tells — and the origin, a detached HEAD and "not a
/// checkout" are asked again after `GitReadPolicy.lifetime`. Branch and origin are kept per HEAD file,
/// so every folder of one checkout shares them. Only answers are remembered: a read that timed out or
/// couldn't start says nothing about the folder and is asked again at the next prompt. The tables are
/// bounded (`maxRemembered`).
///
/// Each call runs with a timeout and `GIT_OPTIONAL_LOCKS=0`, so a read never takes the index lock
/// from a git command the user is running in that folder, and `GIT_TERMINAL_PROMPT=0`, so nothing
/// can wait on a credential prompt.
///
/// `/usr/bin/git` is a stub that opens the "install developer tools" dialog when the Command Line
/// Tools are missing, so it's used only when `xcode-select -p` reports a developer directory;
/// Homebrew's git is preferred when present. With no usable git every read is nil.
public actor GitCLIReader: GitWorkspaceReader {
    /// What one command said. `output` and `refused` are answers about the folder (git exited with
    /// an error: not a checkout, a detached HEAD, no origin); `unavailable` is none (it timed out, was
    /// killed, or couldn't start), so it is never remembered.
    enum Reply: Equatable {
        case output(String)
        case refused
        case unavailable

        var text: String? {
            if case .output(let text) = self { return text }
            return nil
        }
    }

    /// Runs one command. Tests inject one that answers without spawning, to count the reads.
    typealias Runner = @Sendable (_ executable: URL, _ arguments: [String]) async -> Reply

    /// A file as `stat` reports it. Git replaces HEAD through a lock file and a rename, so a branch
    /// switch changes the inode as well as the modification time.
    struct FileStamp: Equatable {
        let inode: UInt64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let size: Int64
    }

    /// A folder's HEAD file, or nil when git said it isn't a checkout (remembered for a lifetime).
    private struct HeadLookup {
        let path: String?
        let readAt: Date
    }

    /// The branch HEAD named when it had `stamp`; nil is a detached HEAD (or a failed read).
    private struct BranchRead {
        let stamp: FileStamp
        let branch: String?
        let readAt: Date
    }

    private struct OriginRead {
        let url: String?
        let readAt: Date
    }

    /// Entries per table before it starts over: plenty for the folders a session visits.
    static let maxRemembered = 256

    private let timeout: TimeInterval
    private let now: @Sendable () -> Date
    private let runner: Runner
    private var didLookForGit = false
    private var git: URL?
    private var heads: [String: HeadLookup] = [:]       // by folder
    private var branches: [String: BranchRead] = [:]    // by HEAD path
    private var origins: [String: OriginRead] = [:]     // by HEAD path

    public init(timeout: TimeInterval = 2) {
        self.init(timeout: timeout, now: { Date() }, runner: { executable, arguments in
            await GitCLIReader.spawn(executable, arguments, timeout: timeout)
        })
    }

    init(timeout: TimeInterval, now: @escaping @Sendable () -> Date, runner: @escaping Runner) {
        self.timeout = timeout
        self.now = now
        self.runner = runner
    }

    public func workspace(at directory: String) async -> GitWorkspace? {
        guard let git = await gitExecutable(),
              let head = await head(of: directory, git: git),
              let branch = await branch(head: head, directory: directory, git: git),
              let origin = await origin(headPath: head.path, directory: directory, git: git) else { return nil }
        return GitWorkspace(branch: branch, originURL: origin)
    }

    /// The folder's HEAD file and its current stamp. Git is asked on the first visit, once a "not a
    /// checkout" expired, and when the remembered HEAD vanished (the checkout was moved or deleted).
    private func head(of directory: String, git: URL) async -> (path: String, stamp: FileStamp)? {
        if let known = heads[directory] {
            if let path = known.path, let stamp = Self.stamp(ofFile: path) { return (path, stamp) }
            if known.path == nil, GitReadPolicy.isFresh(readAt: known.readAt, now: now()) { return nil }
        }
        let reply = await runner(git, ["-C", directory, "rev-parse", "--git-path", "HEAD"])
        guard reply != .unavailable else { return nil }
        let path = reply.text.map { Self.absolute($0, in: directory) }
        Self.remember(HeadLookup(path: path, readAt: now()), at: directory, in: &heads)
        guard let path, let stamp = Self.stamp(ofFile: path) else { return nil }
        return (path, stamp)
    }

    /// The attached branch, read again when HEAD changed. A detached HEAD is asked again after a
    /// lifetime too.
    private func branch(head: (path: String, stamp: FileStamp), directory: String, git: URL) async -> String? {
        if let known = branches[head.path], known.stamp == head.stamp,
           known.branch != nil || GitReadPolicy.isFresh(readAt: known.readAt, now: now()) {
            return known.branch
        }
        let reply = await runner(git, ["-C", directory, "symbolic-ref", "--quiet", "--short", "HEAD"])
        guard reply != .unavailable else { return nil }
        Self.remember(BranchRead(stamp: head.stamp, branch: reply.text, readAt: now()), at: head.path, in: &branches)
        return reply.text
    }

    private func origin(headPath: String, directory: String, git: URL) async -> String? {
        if let known = origins[headPath], GitReadPolicy.isFresh(readAt: known.readAt, now: now()) {
            return known.url
        }
        let reply = await runner(git, ["-C", directory, "remote", "get-url", "origin"])
        guard reply != .unavailable else { return nil }
        Self.remember(OriginRead(url: reply.text, readAt: now()), at: headPath, in: &origins)
        return reply.text
    }

    private static func remember<Value>(_ value: Value, at key: String, in table: inout [String: Value]) {
        if table[key] == nil, table.count >= maxRemembered { table.removeAll() }
        table[key] = value
    }

    /// `--git-path` answers relative to the folder it ran in (`.git/HEAD`, `../.git/HEAD`), or
    /// absolute for a worktree.
    static func absolute(_ path: String, in directory: String) -> String {
        URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: directory, isDirectory: true))
            .standardizedFileURL.path
    }

    static func stamp(ofFile path: String) -> FileStamp? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return FileStamp(inode: UInt64(info.st_ino),
                         modifiedSeconds: Int(info.st_mtimespec.tv_sec),
                         modifiedNanoseconds: Int(info.st_mtimespec.tv_nsec),
                         size: Int64(info.st_size))
    }

    private func gitExecutable() async -> URL? {
        if didLookForGit { return git }
        for path in ["/opt/homebrew/bin/git", "/usr/local/bin/git"]
        where FileManager.default.isExecutableFile(atPath: path) {
            git = URL(fileURLWithPath: path)
            didLookForGit = true
            return git
        }
        let reply = await runner(URL(fileURLWithPath: "/usr/bin/xcode-select"), ["-p"])
        git = reply.text != nil ? URL(fileURLWithPath: "/usr/bin/git") : nil
        didLookForGit = reply != .unavailable   // a timed-out lookup is tried again next time
        return git
    }

    /// One command through the live runner (`spawn`), with this reader's timeout: its output, or nil.
    func run(_ executable: URL, _ arguments: [String]) async -> String? {
        await Self.spawn(executable, arguments, timeout: timeout).text
    }

    /// The environment every read runs with, built once: copying the app's environment per spawn
    /// was most of a read's own cost.
    private static let environment: [String: String] = {
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        return environment
    }()

    /// The command's trimmed stdout when it exits 0 with output; `refused` when it exits with an error
    /// (or no output); `unavailable` when it was killed (the timeout) or couldn't start. Output is one
    /// short line, so it is all in the pipe when the command exits:
    /// it is read without waiting for end of file, which never comes while another process still holds
    /// the pipe (a shell that inherited it, a background child of the command). Waiting there parked
    /// a dispatch thread for as long as that process lived.
    static func spawn(_ executable: URL, _ arguments: [String], timeout: TimeInterval) async -> Reply {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.environment = environment
            let output = CloseOnExecPipe.make()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            process.terminationHandler = { finished in
                let data = readAvailable(output.fileHandleForReading)
                let text = String(bytes: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard finished.terminationReason == .exit else {
                    continuation.resume(returning: .unavailable)
                    return
                }
                let succeeded = finished.terminationStatus == 0 && text?.isEmpty == false
                continuation.resume(returning: succeeded ? text.map(Reply.output) ?? .refused : .refused)
            }
            do {
                try process.run()
            } catch {
                continuation.resume(returning: .unavailable)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if process.isRunning { process.terminate() }
            }
        }
    }

    /// Everything already in the pipe, without blocking: stops at end of file or when nothing more is
    /// buffered.
    private static func readAvailable(_ handle: FileHandle) -> Data {
        let descriptor = handle.fileDescriptor
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
#endif
