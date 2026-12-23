import XCTest
@testable import Domain
@testable import Infrastructure

/// A disk-cache hit rewrites the file's last-access stamp only when it is a day old (#160): the LRU
/// needs no finer resolution, and every avatar is read on every relayout.
final class DiskImageCacheAccessTests: XCTestCase {
    private var dir: URL!
    private let avatar = URL(string: "https://avatars.githubusercontent.com/u/1?v=4")!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bosun-avatar-access-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private var file: URL { dir.appendingPathComponent(DiskImageCache.filename(for: avatar)) }

    private func stamp(_ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    }

    private func modified() throws -> Date {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
    }

    func testAHitOnARecentlyStampedFileLeavesTheStamp() async throws {
        let cache = DiskImageCache(directory: dir)
        await cache.store(Data("png".utf8), for: avatar)
        let hourAgo = Date().addingTimeInterval(-3600).rounded()
        try stamp(hourAgo)

        _ = await cache.data(for: avatar)

        XCTAssertEqual(try modified(), hourAgo)
    }

    func testAHitOnADayOldFileMovesTheStampToNow() async throws {
        let cache = DiskImageCache(directory: dir)
        await cache.store(Data("png".utf8), for: avatar)
        try stamp(Date().addingTimeInterval(-2 * AvatarCacheEviction.accessResolution))

        _ = await cache.data(for: avatar)

        XCTAssertLessThan(abs(try modified().timeIntervalSinceNow), 60, "the hit keeps it in the LRU")
    }
}

private extension Date {
    /// Whole seconds, so the file system's stamp compares equal after the round trip.
    func rounded() -> Date { Date(timeIntervalSince1970: timeIntervalSince1970.rounded()) }
}
