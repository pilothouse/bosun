import Application
import Domain
import Foundation

// `Process` exists only on macOS; on iOS there is no shell or ssh to run.
#if os(macOS)

/// `AgentTapRunner` over `Process` (#137): runs a local `sh` or an `ssh` that rides a pane's control
/// socket, feeds it the poll script on stdin, and returns its stdout. stderr is dropped — ssh's
/// complaints about a missing socket aren't the tile's business; `AgentTap.parse` rejects the output.
///
/// A poll holds no thread while it runs (#146): stdout arrives through `readabilityHandler` and the
/// deadline is a timer. The app shares one pool of ~80 dispatch workers, and a worker parked in
/// `readDataToEndOfFile`/`waitUntilExit` per poll used it up once enough polls hung. After that nothing
/// that needs a worker ran — not the process-exit notification `waitUntilExit` was waiting for, not
/// AppKit's window-state save — so closing the window or quitting hung the app.
///
/// Nor does it block a thread feeding stdin: the script goes in as a file (`StdinFile`), never through a
/// pipe that could fill up before the child reads it.
///
/// stdout is drained while the process runs: a transcript chunk is up to 256 KB, and a child blocked on
/// a full 64 KB pipe would never exit. A poll that reaches `timeout` is killed (SIGTERM, then SIGKILL a
/// second later) and returns empty, so `AgentTap.parse` rejects it as a failed poll; a mux client waits
/// forever on a master whose link died but hasn't timed out yet. The call returns at that deadline even
/// if a grandchild (a `tail` stuck on a dead mount) still holds the pipe open, so the caller's "one poll
/// in flight" never sticks.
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
        let input = try StdinFile.make(containing: Data(invocation.stdin.utf8))
        // Close-on-exec, so a terminal shell started meanwhile can't hold the poll's stdout open.
        let output = CloseOnExecPipe.make()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        // The child reads its own copy of the descriptor.
        try? input.close()
        let poll = RunningPoll(process: process, stdout: output.fileHandleForReading)
        return await withCheckedContinuation { continuation in
            poll.start(timeout: timeout, continuation: continuation)
        }
    }
}

/// A child's stdin as an unlinked temporary file holding `bytes`, read from the start.
///
/// Not a pipe: a pipe holds only what its buffer does until the child reads, and macOS sizes that buffer
/// itself — up to 64 KB, but just 512 bytes while the system's pipe memory runs high. The runner used to
/// write the 4 KB poll script into a pipe before launch, so on such a pipe the write never returned: each
/// stuck poll parked a Swift concurrency thread for good, and once one per core was parked no task and
/// no default-QoS dispatch work ran again — the app stalled. A file takes any size at once, needs no
/// writer while the child runs, and never raises SIGPIPE. Close-on-exec for the same reason as
/// `CloseOnExecPipe`; `Process` duplicates it onto the child's stdin, and the duplicate doesn't carry it.
private enum StdinFile {
    static func make(containing bytes: Data) throws -> FileHandle {
        var template = Array(FileManager.default.temporaryDirectory
            .appendingPathComponent("bosun-tap.XXXXXX").path.utf8CString)
        let descriptor = mkostemp(&template, O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        unlink(template)
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try file.write(contentsOf: bytes)
        try file.seek(toOffset: 0)
        return file
    }
}

/// One poll in flight. Returns stdout at end of file, or empty at the deadline, whichever comes first —
/// exactly once. Holds itself alive through its read handler and deadline timer until both are done.
private final class RunningPoll: @unchecked Sendable {
    /// How long a poll that ignored SIGTERM gets before SIGKILL.
    private static let killGrace: TimeInterval = 1

    private let process: Process
    private let stdout: FileHandle
    private let lock = NSLock()
    private var received = Data()
    private var continuation: CheckedContinuation<Data, Never>?

    init(process: Process, stdout: FileHandle) {
        self.process = process
        self.stdout = stdout
    }

    func start(timeout: TimeInterval, continuation: CheckedContinuation<Data, Never>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
        stdout.readabilityHandler = { [self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                finish(returning: nil)
            } else {
                lock.lock()
                received.append(chunk)
                lock.unlock()
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [self] in
            // Fail the poll first: output the kill lets through is cut short.
            finish(returning: Data())
            guard process.isRunning else { return }
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.killGrace) { [self] in
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }

    /// Resume with `data`, or with everything read when nil. Later calls do nothing. The handle is not
    /// closed here: a read handler may be inside `availableData` right now, and reading a closed handle
    /// raises. The pipe closes when the handle is released.
    private func finish(returning data: Data?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        let result = data ?? received
        lock.unlock()
        guard let pending else { return }
        stdout.readabilityHandler = nil
        pending.resume(returning: result)
    }
}
#endif
