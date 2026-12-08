import Foundation
import Network

/// Whether this Mac has a usable network path, and a callback when it comes back (#109). Panes that
/// lost their SSH connection retry at once on `onRestored` instead of waiting out their backoff.
/// `isUp` starts optimistic: before the first path update arrives, nothing is known to be down.
final class NetworkWatch {
    private let monitor = NWPathMonitor()
    private(set) var isUp = true
    /// Fired on the main queue when the path goes from unsatisfied to satisfied.
    var onRestored: (() -> Void)?

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            DispatchQueue.main.async { self?.update(up) }
        }
        monitor.start(queue: DispatchQueue(label: "dev.anvas.bosun.network-watch", qos: .utility))
    }

    deinit { monitor.cancel() }

    private func update(_ up: Bool) {
        let wasUp = isUp
        isUp = up
        if up, !wasUp { onRestored?() }
    }
}
