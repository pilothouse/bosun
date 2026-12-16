import Application
import Domain
import Foundation

// `Process` exists only on macOS; on iOS there is no shell or ssh to run.
#if os(macOS)

/// `AgentTapRunner` over `Process` (#137): runs a local `sh` or an `ssh` that rides a pane's control
/// socket, feeds it the poll script on stdin, and returns its stdout. stderr is dropped — ssh's
/// complaints about a missing socket aren't the tile's business; `AgentTap.parse` rejects the output.
///
/// Unlike `GitCLIReader.run`, stdout is drained while the process runs: a transcript chunk is up to
/// 256 KB, and a child blocked on a full 64 KB pipe would never exit. A poll is killed after `timeout`
/// because a mux client waits forever on a master whose link died but hasn't timed out yet — and the
/// call returns at that deadline even if a grandchild (a `tail` stuck on a dead mount) still holds the
/// pipe open, so the caller's "one poll in flight" never sticks. The stranded read ends with it.
public struct ProcessAgentTapRunner: AgentTapRunner {
    private let timeout: TimeInterval

    public init(timeout: TimeInterval = 8) {
        self.timeout = timeout
    }

    public func run(_ invocation: AgentTapInvocation) async throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: invocation.executable)
        process.arguments = invocation.arguments
        process.environment = ProcessInfo.processInfo.environment.merging(invocation.environment) { _, new in new }
        let input = Pipe()
        let output = Pipe()
        // The script is a few KB, far below the pipe buffer, so writing it before launch can't block, and
        // can't raise SIGPIPE either: our own read end is still open.
        input.fileHandleForWriting.write(Data(invocation.stdin.utf8))
        try input.fileHandleForWriting.close()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        return await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            DispatchQueue.global(qos: .utility).async {
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                once.resume(data)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if process.isRunning { process.terminate() }
                // Give the pipe a moment to close after the kill, then return whatever arrived: empty
                // here, so `AgentTap.parse` rejects it as a failed poll.
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) { once.resume(Data()) }
            }
        }
    }
}

/// Resumes a continuation the first time only: the read finishing and the deadline race.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Never>?

    init(_ continuation: CheckedContinuation<Data, Never>) {
        self.continuation = continuation
    }

    func resume(_ data: Data) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: data)
    }
}
#endif
