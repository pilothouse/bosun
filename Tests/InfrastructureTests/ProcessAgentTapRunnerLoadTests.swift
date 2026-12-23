import XCTest
import Domain
@testable import Infrastructure

/// How `ProcessAgentTapRunner` behaves under load and past its deadline (#146), apart from the poll
/// script itself (`ProcessAgentTapRunnerTests`). Each case runs plain `/bin/sh` scripts.
///
/// The app shares one pool of ~80 dispatch worker threads. A runner that parks a worker for each poll
/// in flight used up that pool once enough polls hung, and then nothing that needs a worker ran
/// again: not Foundation's process-exit notification the parked workers were waiting for, and not
/// AppKit's window-state save, so closing the window or quitting hung the app.
final class ProcessAgentTapRunnerLoadTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("AgentTapLoad-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for pid in pids(in: "*.pid") { kill(pid, SIGKILL) }
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Fixtures

    private func shell(_ script: String) -> AgentTapInvocation {
        AgentTapInvocation(executable: "/bin/sh", arguments: [], environment: [:], stdin: script)
    }

    /// Start `count` polls of `invocation` at once; `finished` is fulfilled with every output once all
    /// have returned. Polls run in a detached task, so a runner that never returns fails the wait
    /// instead of hanging the test.
    private func startPolls(_ count: Int, of invocation: AgentTapInvocation, timeout: TimeInterval,
                            finished: XCTestExpectation) -> Outputs {
        let outputs = Outputs()
        let runner = ProcessAgentTapRunner(timeout: timeout)
        Task.detached {
            await withTaskGroup(of: Data.self) { group in
                for _ in 0..<count {
                    group.addTask { (try? await runner.run(invocation)) ?? Data() }
                }
                for await data in group { await outputs.add(data) }
            }
            finished.fulfill()
        }
        return outputs
    }

    /// Pids the scripts wrote to files matching `pattern` under `root`.
    private func pids(in pattern: String) -> [Int32] {
        guard let root, let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        let suffix = pattern.replacingOccurrences(of: "*", with: "")
        return names.filter { $0.hasSuffix(suffix) }.compactMap { name in
            let text = try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
            return text.flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
    }

    private func isAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

    // MARK: Many polls in flight

    func testPollsInFlightLeaveDispatchWorkersFree() async throws {
        let finished = expectation(description: "every poll returned")
        _ = startPolls(100, of: shell("sleep 2; echo done\n"), timeout: 20, finished: finished)
        try await Task.sleep(for: .milliseconds(500))

        let probe = expectation(description: "a utility work item ran while the polls were in flight")
        DispatchQueue.global(qos: .utility).async { probe.fulfill() }
        await fulfillment(of: [probe], timeout: 1)
        await fulfillment(of: [finished], timeout: 15)
    }

    func testEveryConcurrentPollReturnsItsOutput() async throws {
        let finished = expectation(description: "every poll returned")
        let outputs = startPolls(100, of: shell("sleep 1; echo done\n"), timeout: 20, finished: finished)
        await fulfillment(of: [finished], timeout: 15)
        let all = await outputs.all
        XCTAssertEqual(all, Array(repeating: Data("done\n".utf8), count: 100))
    }

    // MARK: A script bigger than the pipe

    /// macOS gives a new pipe only 512 bytes while the system's pipe memory runs high. The runner wrote
    /// the 4 KB poll script into the stdin pipe before the child started, so with nobody reading yet the
    /// write never returned: each stuck poll parked a Swift concurrency thread for good, and once one
    /// per core was parked no task or default-QoS dispatch work ran again. A script bigger than any
    /// pipe (64 KB) stands in for that small pipe without touching the machine's pipe memory.
    func testAScriptBiggerThanAnyPipeBufferStillRuns() async throws {
        let filler = String(repeating: "# pads the script past the biggest pipe buffer macOS hands out\n",
                            count: 2_000)
        let finished = expectation(description: "the poll returned")
        let outputs = startPolls(1, of: shell(filler + "echo done\n"), timeout: 5, finished: finished)
        await fulfillment(of: [finished], timeout: 8)
        let all = await outputs.all
        XCTAssertEqual(all, [Data("done\n".utf8)])
    }

    // MARK: Done before the deadline

    /// A poll that ended lets go of its pipe at once (#156). Its deadline used to hold the poll — the
    /// process, its pipe and what it read — until the timeout passed, ≥ 8 s per poll in the app.
    func testAFinishedPollReleasesItsPipeAtOnce() async throws {
        let before = openPipes()
        let finished = expectation(description: "every poll returned")
        _ = startPolls(20, of: shell("echo done\n"), timeout: 30, finished: finished)
        await fulfillment(of: [finished], timeout: 10)
        // Foundation reaps the children a moment after their output ends.
        let settled = Date() + 3
        while openPipes() > before, Date() < settled { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertLessThanOrEqual(openPipes(), before, "finished polls still hold their pipes")
    }

    /// Descriptors of this process that are pipes.
    private func openPipes() -> Int {
        (0..<getdtablesize()).filter { descriptor in
            var info = stat()
            return fstat(descriptor, &info) == 0 && (info.st_mode & S_IFMT) == S_IFIFO
        }.count
    }

    // MARK: Past the deadline

    func testAPollPastItsDeadlineReturnsEmpty() async throws {
        let finished = expectation(description: "the poll returned")
        let outputs = startPolls(1, of: shell("echo partial; sleep 30\n"), timeout: 0.5, finished: finished)
        await fulfillment(of: [finished], timeout: 4)
        let all = await outputs.all
        XCTAssertEqual(all, [Data()])
    }

    func testThePollProcessIsKilledEvenWhenItIgnoresSIGTERM() async throws {
        let pidFile = root.appendingPathComponent("poll.pid").path
        let finished = expectation(description: "the poll returned")
        // The shell outlives SIGTERM; its `sleep` (whose pid is saved for tearDown) holds the pipe. The
        // deadline leaves the shell time to set its trap even on a busy machine: SIGTERM before the trap
        // would end it the ordinary way.
        let script = "trap '' TERM; echo $$ > '\(pidFile)'; sleep 30 & echo $! > '\(root.path)/sleep.pid'; wait\n"
        _ = startPolls(1, of: shell(script), timeout: 2, finished: finished)
        await fulfillment(of: [finished], timeout: 6)
        let pid = try XCTUnwrap(pids(in: "poll.pid").first)
        // A killed child stays visible to `kill(pid, 0)` until Foundation reaps it, a moment later.
        let reaped = Date() + 2
        while isAlive(pid), Date() < reaped { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(isAlive(pid), "the poll's shell is still running after its deadline")
    }
}

/// Outputs collected across concurrent polls.
private actor Outputs {
    private(set) var all: [Data] = []
    func add(_ data: Data) { all.append(data) }
}
