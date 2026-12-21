import Domain
import Foundation

/// Watches whether the app's shared dispatch pool still runs work, from a thread of its own: the pool
/// can't watch itself. Every `DispatchStallDetector.checkInterval` it posts a ping block to the pool and
/// asks the detector whether the last one is overdue.
///
/// When the pool stalls, macOS drops the Quit Apple event (Dock, Activity Monitor) before Bosun sees it
/// and AppKit hangs on ⌘Q, so the monitor tells the window (`onChange(true)`, on the main queue, which
/// the main run loop drains without the pool) and saves a stack report naming what blocked the
/// workers. `onChange(false)` follows if the pool recovers.
final class DispatchHealthMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var detector = DispatchStallDetector()
    private let reportFolder: URL
    private let onChange: @MainActor (Bool) -> Void

    init(reportFolder: URL, onChange: @escaping @MainActor (Bool) -> Void) {
        self.reportFolder = reportFolder
        self.onChange = onChange
    }

    /// Whether the pool is stalled right now (read by the quit watchdog).
    var isStalled: Bool { lock.withLock { detector.isStalled } }

    func start() {
        let thread = Thread { [self] in watch() }
        thread.name = "bosun.dispatch-health"
        thread.qualityOfService = .utility
        thread.start()
    }

    private func watch() {
        while true {
            let now = ProcessInfo.processInfo.systemUptime
            let (event, postPing) = lock.withLock { () -> (DispatchStallDetector.Event?, Bool) in
                let event = detector.check(at: now)
                guard detector.needsPing else { return (event, false) }
                detector.pingSent(at: now)
                return (event, true)
            }
            if postPing {
                DispatchQueue.global(qos: .default).async { [self] in pingServed() }
            }
            if event == .began {
                tell(stalled: true)
                StallReporter.capture(.dispatch, into: reportFolder)
            }
            Thread.sleep(forTimeInterval: DispatchStallDetector.checkInterval)
        }
    }

    private func pingServed() {
        let event = lock.withLock { detector.pingServed() }
        if event == .ended {
            Log.app.notice("stall: dispatch pool recovered")
            tell(stalled: false)
        }
    }

    private func tell(stalled: Bool) {
        let onChange = onChange
        DispatchQueue.main.async { MainActor.assumeIsolated { onChange(stalled) } }
    }
}
