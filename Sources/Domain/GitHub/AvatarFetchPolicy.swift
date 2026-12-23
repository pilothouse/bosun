import Foundation

/// How avatars are fetched (#160). GitHub's avatar host serves any size through `s=`, and an avatar is
/// never drawn above 128 px (see the App layer's `AvatarLoader`), so asking for that size downloads
/// 4–11× fewer bytes than the ~460 px original the API's URLs point at. A failed avatar (offline at
/// launch, a 404) is tried again after `failureRetryDelay` rather than never.
public enum AvatarFetchPolicy {
    /// How long a failed avatar keeps its placeholder before the next draw asks again.
    public static let failureRetryDelay: TimeInterval = 300

    /// `url` asking GitHub's avatar host for a `pixels`-wide image; any other URL as it is. The query
    /// is edited as the raw string — any `s=` pair dropped, `s=<pixels>` appended — because decoding
    /// and re-encoding it would turn a `%2B` into a `+`, which a server reads as a space.
    public static func sized(_ url: URL, pixels: Int) -> URL {
        guard let host = url.host?.lowercased(), host.hasPrefix("avatars"), host.hasSuffix(".githubusercontent.com"),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let kept = (components.percentEncodedQuery ?? "")
            .split(separator: "&")
            .filter { $0 != "s" && !$0.hasPrefix("s=") }
            .map(String.init)
        components.percentEncodedQuery = (kept + ["s=\(pixels)"]).joined(separator: "&")
        return components.url ?? url
    }

    /// Whether an avatar that failed at `failedAt` may be asked for again at `now`. A clock that went
    /// backwards allows it, so a changed clock can't keep an avatar away.
    public static func mayRetry(failedAt: Date, now: Date) -> Bool {
        let age = now.timeIntervalSince(failedAt)
        return age < 0 || age >= failureRetryDelay
    }
}
