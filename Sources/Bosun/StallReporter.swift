import Darwin
import Domain
import Foundation

/// Saves a stack report of the whole app when it stalls: a fault in the unified log with the thread
/// count, and `/usr/bin/sample` output in `~/Library/Logs/Bosun`. The report shows what every thread is
/// blocked on, which is what a stall on someone else's Mac needs to be diagnosed.
///
/// It runs while the dispatch pool may be starved, so it never needs it: `sample` starts with
/// `posix_spawn` (`Process` waits for exit through a dispatch source) and is reaped with `waitpid` on the
/// calling thread. That blocks for a few seconds — call it only from a dedicated thread.
enum StallReporter {
    /// How long `sample` records, and the most a capture waits for it.
    private static let sampleSeconds = 2
    private static let captureTimeout: TimeInterval = 15

    /// Where reports go: `~/Library/Logs/Bosun`; a UI-test run can point it elsewhere with
    /// `BOSUN_STALL_REPORT_DIR`. Resolved once at launch and handed to whoever captures.
    static func directory(appMode: AppMode, environment: [String: String]) -> URL {
        if appMode == .uiTest, let custom = environment["BOSUN_STALL_REPORT_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Bosun", isDirectory: true)
    }

    /// Log the stall and write the report into `folder`. Returns the report's URL, or nil when `sample`
    /// couldn't run.
    @discardableResult
    static func capture(_ kind: StallReport.Kind, into folder: URL) -> URL? {
        let report = folder.appendingPathComponent(StallReport.fileName(kind: kind, date: Date()))
        Log.app.fault("""
            stall: \(kind.rawValue, privacy: .public) threads=\(threadCount()) \
            report=\(report.path, privacy: .public)
            """)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return runSample(into: report) ? report : nil
    }

    /// This process's thread count, or -1 when the kernel won't say.
    static func threadCount() -> Int32 {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &info, size) == size else { return -1 }
        return info.pti_threadnum
    }

    /// `sample <pid> <seconds> -file <report>` with stdio on /dev/null and none of the app's other
    /// descriptors (`POSIX_SPAWN_CLOEXEC_DEFAULT`); killed if it outlives `captureTimeout`.
    private static func runSample(into report: URL) -> Bool {
        let arguments = ["/usr/bin/sample", String(getpid()), String(sampleSeconds), "-mayDie", "-file", report.path]
        let argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", descriptor == STDIN_FILENO ? O_RDONLY : O_WRONLY, 0)
        }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        var pid: pid_t = 0
        guard posix_spawn(&pid, "/usr/bin/sample", &actions, &attributes, argv, environ) == 0 else {
            Log.app.error("stall: couldn't start sample")
            return false
        }
        let deadline = ProcessInfo.processInfo.systemUptime + captureTimeout
        var status: Int32 = 0
        while waitpid(pid, &status, WNOHANG) == 0 {
            if ProcessInfo.processInfo.systemUptime > deadline {
                kill(pid, SIGKILL)
                waitpid(pid, &status, 0)
                return false
            }
            usleep(100_000)
        }
        return true
    }
}
