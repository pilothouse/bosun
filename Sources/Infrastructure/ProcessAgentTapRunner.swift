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
/// because a mux client waits forever on a master whose link died but hasn't timed out yet.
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
        let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                deadline.cancel()
                continuation.resume(returning: data)
            }
        }
    }
}
#endif
