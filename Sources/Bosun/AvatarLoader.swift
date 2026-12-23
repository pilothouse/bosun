import AppKit
import Domain
import Infrastructure

/// Loads and caches avatar/org-icon images for `AvatarView`. App-layer glue: it owns the in-memory
/// `NSCache<NSURL, NSImage>` and the AppKit decode, and layers an on-disk byte cache
/// (`Infrastructure.DiskImageCache`) underneath so avatars survive restarts and background refreshes
/// don't re-download unchanged images. The testable pieces live inward per CLAUDE.md — the disk I/O
/// in `DiskImageCache`, the LRU eviction rule in `Domain.AvatarCacheEviction` — leaving this class
/// as thin `NSImage`/`NSCache` wiring the App layer can't unit-test anyway.
///
/// Deliberately a `@MainActor` class, not an `actor`: the panels rebuild their whole view tree on
/// every `layout()`, recreating each `AvatarView`. A cache *hit* must therefore be readable
/// synchronously inside `AvatarView.init` — otherwise the placeholder initials would flash on every
/// relayout and resize-drag frame while an `await` round-trips. `NSCache` is itself thread-safe, so
/// the synchronous read is safe; only the disk read, network fetch, and decode happen off-main.
@MainActor
final class AvatarLoader {
    static let shared = AvatarLoader()

    private let cache = NSCache<NSURL, NSImage>()
    private let session: URLSession
    /// Persistent byte cache keyed by URL. GitHub avatar URLs are content-versioned (`…?v=4`), so a
    /// hit never needs revalidation and a changed avatar lands on a fresh key on its own.
    private let disk: DiskImageCache
    /// URLs whose fetch is in flight, mapped to the views' completion closures. Coalesces the
    /// thundering herd of identical requests a rapid resize-drag would otherwise spawn before the
    /// first response lands; the first completion populates the cache and every later relayout hits
    /// the synchronous path. Holds only closures (which capture their view weakly), never views.
    private var inFlight: [URL: [(NSImage) -> Void]] = [:]
    /// URLs that resolved to a non-image / error, and when, so a known-bad avatar isn't re-requested on
    /// every relayout (the placeholder initials stay) — only once `AvatarFetchPolicy.failureRetryDelay`
    /// passed, so avatars that failed while offline at launch still arrive (#160).
    private var failed: [URL: Date] = [:]

    init(session: URLSession = AvatarLoader.makeSession(),
         disk: DiskImageCache = DiskImageCache(directory: DiskImageCache.defaultDirectory())) {
        self.session = session
        self.disk = disk
        // Bound memory: entries are decoded at ≤128 px (`decode`), so 200 of them stay under ~13 MB.
        // An evicted image just reloads from disk (one flash).
        cache.countLimit = 200
        Task { await disk.trim() }   // reclaim any over-budget files left by a prior run, at launch
    }

    /// The avatars' own session. `disk` already keeps every avatar, so the session keeps none:
    /// `URLSession.shared` stored each one a second time in the shared URL cache (#160).
    nonisolated static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }

    /// Synchronous cache read — the no-flicker path used inside `AvatarView.init`.
    func cachedImage(for url: URL) -> NSImage? { cache.object(forKey: url as NSURL) }

    /// Loads `url`, calling `completion` on the main thread once. A cache hit calls back
    /// immediately; otherwise the placeholder stays until the image arrives. Failures are silent
    /// (the caller keeps showing initials).
    func load(_ url: URL, completion: @escaping (NSImage) -> Void) {
        if let hit = cache.object(forKey: url as NSURL) { completion(hit); return }
        if let failedAt = failed[url] {
            guard AvatarFetchPolicy.mayRetry(failedAt: failedAt, now: Date()) else { return }
            failed[url] = nil
        }
        if inFlight[url] != nil { inFlight[url]?.append(completion); return }
        inFlight[url] = [completion]

        Task { @MainActor in
            let image = await Self.resolve(url, disk: disk, session: session)
            let waiters = inFlight.removeValue(forKey: url) ?? []
            if let image {
                cache.setObject(image, forKey: url as NSURL)
                waiters.forEach { $0(image) }
            } else {
                failed[url] = Date()
            }
        }
    }

    /// Off the main actor: resolve the image from disk first, then the network. `DiskImageCache.data`
    /// and `URLSession.data` both suspend without blocking the UI, and `decode` downsamples in this
    /// async context. GitHub is asked for the avatar at `maxPixelSize` (`AvatarFetchPolicy.sized`), not
    /// its ~460 px original; both caches stay keyed by the URL the API gave, so files cached at full
    /// size before keep serving. On a network hit the raw bytes are written to disk so the next launch
    /// reads them without a fetch. We only *construct* the image here — assigning it to a layer
    /// happens back on `@MainActor` in the caller. A corrupt disk file simply fails to decode and
    /// falls through to the network (then the caller's monogram), so it degrades gracefully.
    nonisolated private static func resolve(_ url: URL, disk: DiskImageCache,
                                            session: URLSession) async -> NSImage? {
        if let data = await disk.data(for: url), let image = decode(data) { return image }
        let request = AvatarFetchPolicy.sized(url, pixels: maxPixelSize)
        guard let (data, response) = try? await session.data(from: request) else { return nil }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
        guard let image = decode(data) else { return nil }
        await disk.store(data, for: url)
        return image
    }

    /// The largest avatar is drawn at 26 pt (a comment), at most 200% UI zoom, on a 2× display: 104 px.
    /// Settings' fixed 44 pt avatar is 88 px. Decoding to 128 px covers both with no visible loss, so
    /// a cached image costs ≤64 KB instead of ~0.8 MB for GitHub's ~460 px original.
    nonisolated private static let maxPixelSize = 128

    /// Decode at display size (see `AvatarDownsampler`), so the 200-entry cache stays a few MB.
    nonisolated private static func decode(_ data: Data) -> NSImage? {
        guard let bitmap = AvatarDownsampler.image(from: data, maxPixelSize: maxPixelSize) else { return nil }
        return NSImage(cgImage: bitmap, size: NSSize(width: bitmap.width, height: bitmap.height))
    }
}
