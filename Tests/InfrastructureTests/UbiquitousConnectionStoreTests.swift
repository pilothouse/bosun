import XCTest
@testable import Application
@testable import Domain
@testable import Infrastructure

/// Contract tests for the iCloud sync decorator, exercised against an in-memory `UbiquitousKeyValueStore`
/// fake so the full write-through / tombstone / merge path runs with no live iCloud account. The wrapped
/// local store is a real `JSONFileConnectionStore` over a temp file (the `JSONFileConnectionStoreTests`
/// style), so "writes through to local" is a genuine on-disk assertion.
final class UbiquitousConnectionStoreTests: XCTestCase {
    private var dir: URL!
    private var connURL: URL!
    private var metaURL: URL!
    private var fake: FakeKeyValueStore!
    private let key = "test.connections"

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bosun-sync-tests-\(UUID().uuidString)", isDirectory: true)
        connURL = dir.appendingPathComponent("connections.json")
        metaURL = dir.appendingPathComponent("connections-sync.json")
        fake = FakeKeyValueStore()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeStore(enabled: Bool) -> UbiquitousConnectionStore {
        UbiquitousConnectionStore(
            local: JSONFileConnectionStore(url: connURL),
            cloud: fake, metaURL: metaURL, key: key, enabled: enabled)
    }

    private func ssh(_ name: String) -> Connection {
        Connection(id: UUID(), name: name, kind: .ssh(host: "h", port: 22, user: nil))
    }

    private func pushedSnapshot() throws -> ConnectionSyncSnapshot? {
        guard let data = fake.data(forKey: key) else { return nil }
        return try JSONDecoder().decode(ConnectionSyncSnapshot.self, from: data)
    }

    func testSaveWritesThroughToLocalAndPushesSnapshot() async throws {
        let store = makeStore(enabled: true)
        let conn = ssh("db")
        try await store.save(conn)

        // Local on-disk mirror (a fresh reader hits the file, not the cache).
        let reader = JSONFileConnectionStore(url: connURL)
        let localIDs = try await reader.all().map(\.id)
        XCTAssertEqual(localIDs, [conn.id])

        // And the cloud now carries the same connection, stamped with an updatedAt.
        let snapshot = try pushedSnapshot()
        XCTAssertEqual(snapshot?.connections.map(\.id), [conn.id])
        XCTAssertNotNil(snapshot?.connections.first?.updatedAt, "the push stamps updatedAt")
    }

    func testDeleteRecordsTombstoneInPushedSnapshot() async throws {
        let store = makeStore(enabled: true)
        let conn = ssh("db")
        try await store.save(conn)
        try await store.delete(id: conn.id)

        let snapshot = try pushedSnapshot()
        XCTAssertTrue(snapshot?.connections.isEmpty ?? false, "the record is gone from the cloud blob")
        XCTAssertEqual(snapshot?.connectionTombstones.map(\.id), [conn.id], "a tombstone carries the delete")
    }

    func testDisabledMirrorsLocallyButNeverTouchesICloud() async throws {
        let store = makeStore(enabled: false)
        let conn = ssh("db")
        try await store.save(conn)

        let reader = JSONFileConnectionStore(url: connURL)
        let localIDs = try await reader.all().map(\.id)
        XCTAssertEqual(localIDs, [conn.id], "local write still happens")
        XCTAssertNil(fake.data(forKey: key), "disabled sync pushes nothing to iCloud")
    }

    func testRemoteChangeMergesIntoLocalAndFiresCallback() async throws {
        let store = makeStore(enabled: true)
        let local = ssh("local-a")
        try await store.save(local)

        let fired = Flag()
        await store.start { fired.mark() }

        // Another device publishes a snapshot that also holds a connection we've never seen.
        let remote = ssh("remote-b")
        let cloudSnapshot = ConnectionSyncSnapshot(connections: [remote],
                                                   connectionsOrderUpdatedAt: Date())
        fake.set(try JSONEncoder().encode(cloudSnapshot), forKey: key)
        await store.syncNow()

        let ids = Set(try await store.all().map(\.id))
        XCTAssertTrue(ids.contains(local.id), "local connection survives the merge")
        XCTAssertTrue(ids.contains(remote.id), "the remote connection is merged in")
        XCTAssertTrue(fired.value, "the App layer is told to refresh the rail")
    }

    // MARK: Reporting — what the App layer logs and shows under the Settings checkbox

    func testSuccessfulPushReportsSynced() async throws {
        let store = makeStore(enabled: true)
        let status = StatusRecorder()
        await store.start(onRemoteChange: {}, onStatus: { status.record($0) })

        try await store.save(ssh("db"))

        guard case .synced? = status.last else {
            return XCTFail("expected .synced, got \(String(describing: status.last))")
        }
    }

    /// The regression that made this whole feature invisible: `synchronize()` returning `false` — what
    /// an unentitled build does on every single call — used to be discarded, so a dead sync looked
    /// exactly like a working one. It must be reported, and it must still not fail the user's edit:
    /// sync is best-effort, and the local store remains the source of truth.
    func testSynchronizeFailureIsReportedAndLocalWriteStillLands() async throws {
        let store = makeStore(enabled: true)
        let status = StatusRecorder()
        await store.start(onRemoteChange: {}, onStatus: { status.record($0) })
        fake.synchronizeResult = false

        let conn = ssh("db")
        try await store.save(conn)   // must not throw

        let reader = JSONFileConnectionStore(url: connURL)
        let localIDs = try await reader.all().map(\.id)
        XCTAssertEqual(localIDs, [conn.id], "the local write is unaffected")
        guard case .failed? = status.last else {
            return XCTFail("expected .failed, got \(String(describing: status.last))")
        }
    }

    /// A payload written by a newer schema version — or a truncated one — used to fall into the same
    /// branch as "the cloud is empty", whose response is to publish local state. That silently
    /// clobbered the other device's data. An unreadable remote must be left exactly as it stands.
    func testUnreadableRemoteIsReportedAndLeftUntouched() async throws {
        let garbage = Data("{\"schemaVersion\":99,\"whatever\":true}".utf8)
        fake.set(garbage, forKey: key)

        let store = makeStore(enabled: true)
        let status = StatusRecorder()
        let fired = Flag()
        await store.start(onRemoteChange: { fired.mark() }, onStatus: { status.record($0) })
        await store.syncNow()

        XCTAssertEqual(fake.data(forKey: key), garbage, "the unreadable snapshot is not overwritten")
        XCTAssertFalse(fired.value, "nothing merged, so the rail is not told to reload")
        guard case .failed? = status.last else {
            return XCTFail("expected .failed, got \(String(describing: status.last))")
        }
    }

    /// Leaving the bad snapshot alone in `reconcile` is only worth anything if the user's next edit
    /// doesn't publish straight over it — which is exactly what the plain write path would do.
    func testLocalWritesDoNotPublishOverAnUnreadableRemote() async throws {
        let garbage = Data("{\"schemaVersion\":99,\"whatever\":true}".utf8)
        fake.set(garbage, forKey: key)

        let store = makeStore(enabled: true)
        let status = StatusRecorder()
        await store.start(onRemoteChange: {}, onStatus: { status.record($0) })
        await store.syncNow()          // discovers it can't read the remote

        let conn = ssh("added-after")
        try await store.save(conn)     // the edit still lands locally...

        let reader = JSONFileConnectionStore(url: connURL)
        let localIDs = try await reader.all().map(\.id)
        XCTAssertEqual(localIDs, [conn.id], "the local write is unaffected")
        XCTAssertEqual(fake.data(forKey: key), garbage, "...but it is not published over the remote")
    }

    /// And it recovers on its own: once the cloud holds something readable again (the other device
    /// rewrote it, or this one was upgraded), publishing resumes with no user action.
    func testPublishingResumesOnceTheRemoteBecomesReadable() async throws {
        fake.set(Data("not json".utf8), forKey: key)
        let store = makeStore(enabled: true)
        await store.start(onRemoteChange: {}, onStatus: { _ in })
        await store.syncNow()

        let readable = ConnectionSyncSnapshot(connections: [ssh("from-the-other-mac")])
        fake.set(try JSONEncoder().encode(readable), forKey: key)
        await store.syncNow()

        let conn = ssh("added-after")
        try await store.save(conn)
        let pushedIDs = try pushedSnapshot()?.connections.map(\.id)
        XCTAssertEqual(pushedIDs?.contains(conn.id), true, "the new connection reaches iCloud again")
    }

    /// An empty cloud is the other half of that split: a first device on the account still seeds it.
    func testEmptyRemoteIsSeededFromLocal() async throws {
        let store = makeStore(enabled: true)
        await store.start(onRemoteChange: {}, onStatus: { _ in })
        let conn = ssh("db")
        try await store.save(conn)
        await store.syncNow()

        let pushedIDs = try pushedSnapshot()?.connections.map(\.id)
        XCTAssertEqual(pushedIDs, [conn.id])
    }

    /// A color change is an ordinary edit (#102): it re-stamps `updatedAt`, so the per-record merge
    /// treats it like a rename, and the pushed blob carries the new color to the other devices.
    func testColorChangeBumpsUpdatedAtAndReachesTheCloud() async throws {
        let store = makeStore(enabled: true)
        let conn = ssh("prod")
        try await store.save(conn)
        let before = try XCTUnwrap(try pushedSnapshot()?.connections.first?.updatedAt)

        try await SetConnectionColorUseCase(store: store)(connectionId: conn.id, color: .teal)

        let pushed = try XCTUnwrap(try pushedSnapshot()?.connections.first)
        XCTAssertEqual(pushed.color, .teal)
        XCTAssertGreaterThan(try XCTUnwrap(pushed.updatedAt), before, "the color edit is newer than the create")
    }

    // MARK: Reconciling when nothing changed (#160)

    /// The file's inode: an atomic write replaces the file, so a new inode means it was rewritten.
    private func inode(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int)
    }

    /// A peer re-publishing the same snapshot comes back as an external change. Reconciling it must
    /// cost nothing: no rewrite of either local file, no push, no rail reload.
    func testReconcilingAnUnchangedRemoteWritesPushesAndReloadsNothing() async throws {
        let store = makeStore(enabled: true)
        try await store.save(ssh("db"))   // local and iCloud now hold the same snapshot
        let reloads = Counter()
        await store.start(onRemoteChange: { reloads.bump() }, onStatus: { _ in })
        let connectionsFile = try inode(connURL)
        let sidecarFile = try inode(metaURL)
        fake.resetCounts()

        for _ in 0..<3 { await store.syncNow() }

        XCTAssertEqual(fake.setCount, 0, "nothing new to publish")
        XCTAssertEqual(fake.synchronizeCount, 0, "nothing new to publish")
        XCTAssertEqual(reloads.value, 0, "nothing new to show")
        XCTAssertEqual(try inode(connURL), connectionsFile, "connections.json is not rewritten")
        XCTAssertEqual(try inode(metaURL), sidecarFile, "the sync sidecar is not rewritten")
    }

    /// The remote already holds everything (another device added a connection): merge it in and
    /// reload the rail, but don't publish the same snapshot straight back.
    func testARemoteThatAlreadyHoldsTheMergeIsNotPushedBack() async throws {
        let store = makeStore(enabled: true)
        let reloads = Counter()
        await store.start(onRemoteChange: { reloads.bump() }, onStatus: { _ in })
        let remote = Connection(id: UUID(), name: "from-the-other-mac", kind: .ssh(host: "h", port: 22, user: nil),
                                updatedAt: Date(timeIntervalSince1970: 1_000))
        fake.set(try JSONEncoder().encode(ConnectionSyncSnapshot(
            connections: [remote], connectionsOrderUpdatedAt: Date(timeIntervalSince1970: 1_000))), forKey: key)
        fake.resetCounts()

        await store.syncNow()

        let reader = JSONFileConnectionStore(url: connURL)
        let localIDs = try await reader.all().map(\.id)
        XCTAssertEqual(localIDs, [remote.id], "the remote connection lands locally")
        XCTAssertEqual(reloads.value, 1, "the rail reloads to show it")
        XCTAssertEqual(fake.setCount, 0, "iCloud already holds this exact snapshot")
    }

    /// Convergence: this device holds a newer edit than iCloud (a peer published an older copy over
    /// it). Nothing changes locally, but the newer edit must still be pushed.
    func testANewerLocalEditIsPushedOverAnOlderRemote() async throws {
        let store = makeStore(enabled: true)
        let conn = ssh("renamed-here")
        try await store.save(conn)
        let reloads = Counter()
        await store.start(onRemoteChange: { reloads.bump() }, onStatus: { _ in })
        var older = conn
        older.name = "old-name"
        older.updatedAt = Date(timeIntervalSince1970: 1_000)
        fake.set(try JSONEncoder().encode(ConnectionSyncSnapshot(connections: [older])), forKey: key)
        let connectionsFile = try inode(connURL)
        fake.resetCounts()

        await store.syncNow()

        XCTAssertEqual(fake.synchronizeCount, 1, "the newer local edit is published")
        XCTAssertEqual(try pushedSnapshot()?.connections.map(\.name), ["renamed-here"])
        XCTAssertEqual(reloads.value, 0, "nothing changed locally")
        XCTAssertEqual(try inode(connURL), connectionsFile, "connections.json is not rewritten")
    }

    /// A reconcile reads iCloud, then awaits the local files; a peer's write can land in that gap.
    /// Committing the merge of the value read first would overwrite the peer's write: the reconcile
    /// must merge again instead.
    func testAPeerWriteThatLandsDuringAReconcileIsMergedNotOverwritten() async throws {
        let store = makeStore(enabled: true)
        let mine = ssh("mine")
        try await store.save(mine)
        let peerA = ssh("peer-a")
        let peerB = ssh("peer-b")
        let stamp = Date()
        fake.set(try JSONEncoder().encode(ConnectionSyncSnapshot(connections: [peerA])), forKey: key)
        fake.replaceAfterNextRead(with: try JSONEncoder().encode(ConnectionSyncSnapshot(
            connections: [peerA, peerB], connectionsOrderUpdatedAt: stamp)), forKey: key)

        await store.syncNow()

        let published = Set(try pushedSnapshot()?.connections.map(\.id) ?? [])
        XCTAssertEqual(published, [mine.id, peerA.id, peerB.id])
    }

    func testTurningSyncOffReportsOffAndLeavesTheCloudAlone() async throws {
        let store = makeStore(enabled: true)
        let status = StatusRecorder()
        await store.start(onRemoteChange: {}, onStatus: { status.record($0) })
        try await store.save(ssh("db"))
        let published = fake.data(forKey: key)

        await store.setEnabled(false)

        guard case .off? = status.last else {
            return XCTFail("expected .off, got \(String(describing: status.last))")
        }
        XCTAssertEqual(fake.data(forKey: key), published,
                       "opting out stops participating; it does not wipe the other devices")
    }
}

/// In-memory stand-in for `NSUbiquitousKeyValueStore`. `@unchecked Sendable` — a lock guards the dict.
///
/// `synchronizeResult` is settable because it used to be hardcoded `true`, which is exactly the case
/// that hid the real bug: on an unentitled build the live store returns `false` from every call, and
/// the production code discarded the value, so a completely dead sync passed these tests.
private final class FakeKeyValueStore: UbiquitousKeyValueStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private var landing: [String: Data] = [:]
    private var handler: (@Sendable () -> Void)?
    private var syncResult = true
    private var sets = 0
    private var synchronizes = 0

    var synchronizeResult: Bool {
        get { lock.withLock { syncResult } }
        set { lock.withLock { syncResult = newValue } }
    }

    /// How many writes and pushes reached the store since the last `resetCounts()`.
    var setCount: Int { lock.withLock { sets } }
    var synchronizeCount: Int { lock.withLock { synchronizes } }
    func resetCounts() { lock.withLock { sets = 0; synchronizes = 0 } }

    /// A peer's write landing right after the next read of `key`: that read still sees the old value.
    func replaceAfterNextRead(with data: Data, forKey key: String) {
        lock.withLock { landing[key] = data }
    }

    func data(forKey key: String) -> Data? {
        lock.withLock {
            let value = storage[key]
            if let next = landing.removeValue(forKey: key) { storage[key] = next }
            return value
        }
    }
    func set(_ data: Data?, forKey key: String) { lock.withLock { storage[key] = data; sets += 1 } }
    func synchronize() -> Bool { lock.withLock { synchronizes += 1; return syncResult } }
    func observeExternalChanges(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { self.handler = handler }
    }
}

/// Collects what the decorator reported, the way the App layer does. Lock-guarded for the same reason
/// as `Flag`: the callback is `@Sendable`.
private final class StatusRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [SyncStatus] = []
    var all: [SyncStatus] { lock.withLock { stored } }
    var last: SyncStatus? { lock.withLock { stored.last } }
    func record(_ status: SyncStatus) { lock.withLock { stored.append(status) } }
}

/// How many times the remote-change callback fired. Lock-guarded like `Flag`.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    var value: Int { lock.withLock { stored } }
    func bump() { lock.withLock { stored += 1 } }
}

/// A lock-guarded flag the `@Sendable` remote-change callback can set without tripping Sendable
/// diagnostics — the synchronous twin of the callback the App layer installs.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool { lock.withLock { stored } }
    func mark() { lock.withLock { stored = true } }
}
