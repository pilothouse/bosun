import XCTest
@testable import Domain

/// The user's ghostty files a Bosun terminal config reads, which stamp the tinted-config cache (#158).
final class GhosttyConfigFilesTests: XCTestCase {
    func testReadsTheXdgPairThenTheApplicationSupportPair() {
        // ghostty 1.3's load order: each pre-1.3 `config` name before its `config.ghostty` sibling.
        let paths = GhosttyConfigFiles.defaultPaths(xdgConfigHome: "/cfg", home: "/home/u",
                                                    applicationSupport: "/home/u/Library/Application Support")
        XCTAssertEqual(paths, [
            "/cfg/ghostty/config",
            "/cfg/ghostty/config.ghostty",
            "/home/u/Library/Application Support/com.mitchellh.ghostty/config",
            "/home/u/Library/Application Support/com.mitchellh.ghostty/config.ghostty",
        ])
    }

    func testWithoutXdgConfigHomeTheXdgPairIsUnderHomeDotConfig() {
        let paths = GhosttyConfigFiles.defaultPaths(xdgConfigHome: nil, home: "/home/u", applicationSupport: "/as")
        XCTAssertEqual(Array(paths.prefix(2)), ["/home/u/.config/ghostty/config", "/home/u/.config/ghostty/config.ghostty"])
    }

    func testAnEmptyXdgConfigHomeCountsAsUnset() {
        // ghostty reads the variable only when it is set and not empty.
        let paths = GhosttyConfigFiles.defaultPaths(xdgConfigHome: "", home: "/home/u", applicationSupport: "/as")
        XCTAssertEqual(paths.first, "/home/u/.config/ghostty/config")
    }
}
