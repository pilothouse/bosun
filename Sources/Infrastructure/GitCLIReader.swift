import Application
import Domain
import Foundation

// `Process` exists only on macOS; on iOS there is no local git to run.
#if os(macOS)

/// `GitWorkspaceReader` over the `git` CLI: `symbolic-ref` for the attached branch (fails on a
/// detached HEAD) and `remote get-url origin` for the remote. The CLI understands worktrees, nested
/// folders, and `insteadOf` rewrites, so nothing here parses `.git` by hand.
///
/// Each call runs with a timeout and `GIT_OPTIONAL_LOCKS=0`, so a read never takes the index lock
/// from a git command the user is running in that folder, and `GIT_TERMINAL_PROMPT=0`, so nothing
/// can wait on a credential prompt.
///
/// `/usr/bin/git` is a stub that opens the "install developer tools" dialog when the Command Line
/// Tools are missing, so it's used only when `xcode-select -p` reports a developer directory;
/// Homebrew's git is preferred when present. With no usable git every read is nil.
public actor GitCLIReader: GitWorkspaceReader {
    private let timeout: TimeInterval
    private var didLookForGit = false
    private var git: URL?

    public init(timeout: TimeInterval = 2) {
        self.timeout = timeout
    }

    public func workspace(at directory: String) async -> GitWorkspace? {
        guard let git = await gitExecutable(),
              let branch = await run(git, ["-C", directory, "symbolic-ref", "--quiet", "--short", "HEAD"]),
              let origin = await run(git, ["-C", directory, "remote", "get-url", "origin"]) else { return nil }
        return GitWorkspace(branch: branch, originURL: origin)
    }

    private func gitExecutable() async -> URL? {
        if didLookForGit { return git }
        for path in ["/opt/homebrew/bin/git", "/usr/local/bin/git"]
        where FileManager.default.isExecutableFile(atPath: path) {
            git = URL(fileURLWithPath: path)
            didLookForGit = true
            return git
        }
        let hasDeveloperTools = await run(URL(fileURLWithPath: "/usr/bin/xcode-select"), ["-p"]) != nil
        git = hasDeveloperTools ? URL(fileURLWithPath: "/usr/bin/git") : nil
        didLookForGit = true
        return git
    }

    /// The command's trimmed stdout when it exits 0 with output, else nil (failure, timeout, or a
    /// missing executable). Output is one short line, so it is all in the pipe when the command exits:
    /// it is read without waiting for end of file, which never comes while another process still holds
    /// the pipe (a shell that inherited it, a background child of the command). Waiting there parked
    /// a dispatch thread for as long as that process lived.
    func run(_ executable: URL, _ arguments: [String]) async -> String? {
        let timeout = timeout
        return await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            var environment = ProcessInfo.processInfo.environment
            environment["GIT_OPTIONAL_LOCKS"] = "0"
            environment["GIT_TERMINAL_PROMPT"] = "0"
            process.environment = environment
            let output = CloseOnExecPipe.make()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            process.terminationHandler = { finished in
                let data = Self.readAvailable(output.fileHandleForReading)
                let text = String(bytes: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let succeeded = finished.terminationStatus == 0 && text?.isEmpty == false
                continuation.resume(returning: succeeded ? text : nil)
            }
            do {
                try process.run()
            } catch {
                continuation.resume(returning: nil)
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
