import Foundation

/// How avatars are fetched (#160). GitHub's avatar host serves any size through `s=`, and an avatar is
/// never drawn above 128 px (see the App layer's `AvatarLoader`), so asking for that size downloads
/// 4–11× fewer bytes than the ~460 px original the API's URLs point at. A failed avatar (offline at
/// launch, a 404) is tried again after `failureRetryDelay` rather than never.
public enum AvatarFetchPolicy {
    /// How long a failed avatar keeps its placeholder before the next draw asks again.
    public static let failureRetryDelay: TimeInterval = 300

    /// `url` asking GitHub's avatar host for a `pixels`-wide image; any other URL as it is.
    public static func sized(_ url: URL, pixels: Int) -> URL {
        guard let host = url.host?.lowercased(), host.hasPrefix("avatars"), host.hasSuffix(".githubusercontent.com"),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var query = (components.queryItems ?? []).filter { $0.name != "s" }
        query.append(URLQueryItem(name: "s", value: String(pixels)))
        components.queryItems = query
        return components.url ?? url
    }

    /// Whether an avatar that failed at `failedAt` may be asked for again at `now`. A clock that went
    /// backwards allows it, so a changed clock can't keep an avatar away.
    public static func mayRetry(failedAt: Date, now: Date) -> Bool {
        let age = now.timeIntervalSince(failedAt)
        return age < 0 || age >= failureRetryDelay
    }
}
