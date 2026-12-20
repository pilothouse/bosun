import XCTest
import Application
import Infrastructure

/// `CachingTokenStore` keeps the token in memory in front of the Keychain so the API client's
/// per-request `load` doesn't read the Keychain every time. Driven against a counting backing store:
/// repeated loads cost one backing read, and every write or forget makes the cache follow.
final class CachingTokenStoreTests: XCTestCase {
    func testRepeatedLoadsReadTheBackingStoreOnce() async throws {
        let backing = CountingTokenStore(token: "gho_one")
        let store = CachingTokenStore(backing: backing)

        for _ in 0..<10 {
            let token = try await store.load()
            XCTAssertEqual(token, "gho_one")
        }

        let loads = await backing.loads
        XCTAssertEqual(loads, 1)
    }

    func testSaveReplacesTheCachedToken() async throws {
        let backing = CountingTokenStore(token: "gho_old")
        let store = CachingTokenStore(backing: backing)
        _ = try await store.load()

        try await store.save("gho_new")
        let token = try await store.load()

        XCTAssertEqual(token, "gho_new")
        let (loads, saved) = (await backing.loads, await backing.token)
        XCTAssertEqual(loads, 1, "the saved token is served from memory")
        XCTAssertEqual(saved, "gho_new", "the write still reaches the backing store")
    }

    func testDeleteDropsTheCachedToken() async throws {
        let backing = CountingTokenStore(token: "gho_one")
        let store = CachingTokenStore(backing: backing)
        _ = try await store.load()

        try await store.delete()
        let token = try await store.load()

        XCTAssertNil(token, "signed out: the old token is never sent again")
        let loads = await backing.loads
        XCTAssertEqual(loads, 2)
    }

    func testForgetCachedTokenMakesTheNextLoadReadTheBackingStore() async throws {
        let backing = CountingTokenStore(token: "gho_old")
        let store = CachingTokenStore(backing: backing)
        _ = try await store.load()
        await backing.replaceOutsideTheCache(with: "gho_newer")

        await store.forgetCachedToken()
        let token = try await store.load()

        XCTAssertEqual(token, "gho_newer")
        let loads = await backing.loads
        XCTAssertEqual(loads, 2)
    }

    func testSignedOutLoadsAreNotCached() async throws {
        let backing = CountingTokenStore(token: nil)
        let store = CachingTokenStore(backing: backing)
        let first = try await store.load()
        XCTAssertNil(first)

        await backing.replaceOutsideTheCache(with: "gho_later")
        let second = try await store.load()

        XCTAssertEqual(second, "gho_later", "a missing token is re-checked, not remembered")
    }

    func testAFailedLoadIsRetriedNextTime() async throws {
        let backing = CountingTokenStore(token: "gho_one")
        let store = CachingTokenStore(backing: backing)
        await backing.failNextLoad()

        do {
            _ = try await store.load()
            XCTFail("expected the backing failure to surface")
        } catch {}
        let token = try await store.load()

        XCTAssertEqual(token, "gho_one")
    }
}

/// A token store that counts backing reads, standing in for the Keychain.
actor CountingTokenStore: GitHubTokenStore {
    private(set) var token: String?
    private(set) var loads = 0
    private var failNext = false

    init(token: String?) { self.token = token }

    func load() throws -> String? {
        loads += 1
        if failNext {
            failNext = false
            throw CocoaError(.fileReadUnknown)
        }
        return token
    }

    func save(_ token: String) { self.token = token }
    func delete() { token = nil }

    /// Change the stored token without going through the cache (another writer).
    func replaceOutsideTheCache(with token: String?) { self.token = token }
    func failNextLoad() { failNext = true }
}
