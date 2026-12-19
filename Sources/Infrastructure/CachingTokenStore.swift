import Application
import Foundation

/// Keeps the OAuth token in memory in front of another `GitHubTokenStore` (the Keychain), so the API
/// client's per-request `load` stops costing a `SecItemCopyMatching` + `securityd` round trip: one
/// backing read per session instead of one per request.
///
/// Correct only while every write goes through this instance — `CompositionRoot` wires one shared
/// copy into the API client and the sign-in / sign-out paths. `save` replaces the cached token,
/// `delete` drops it, and `forgetCachedToken` (the client's 401 path) drops it so the next `load`
/// re-reads the backing store. Only a non-empty token is cached: signed out, every `load` asks
/// the backing store, so a token saved elsewhere is still found.
public actor CachingTokenStore: GitHubTokenStore {
    private let backing: GitHubTokenStore
    private var cached: String?
    /// Bumped by every write and every forget. A backing `load` that overlapped one of them may
    /// have read the old token, so it returns that value to its caller but doesn't cache it.
    private var generation = 0

    public init(backing: GitHubTokenStore) {
        self.backing = backing
    }

    public func load() async throws -> String? {
        if let cached { return cached }
        let started = generation
        let token = try await backing.load()
        if generation == started, let token, !token.isEmpty { cached = token }
        return token
    }

    public func save(_ token: String) async throws {
        dropCache()
        try await backing.save(token)
        dropCache()   // a load that ran during the write must not cache what it read
        cached = token.isEmpty ? nil : token
    }

    public func delete() async throws {
        dropCache()
        try await backing.delete()
        dropCache()
    }

    /// `async` like the port's default (`GitHubTokenStore`'s no-op extension): a synchronous version
    /// would lose overload resolution to that default in async callers, which would then forget nothing.
    public func forgetCachedToken() async {
        dropCache()
    }

    /// Clear the cached token and invalidate any backing `load` still in flight.
    private func dropCache() {
        generation += 1
        cached = nil
    }
}
