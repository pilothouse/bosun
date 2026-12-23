import XCTest
@testable import Domain

/// What a terminal bell does on the Mac itself (#157), beside the in-app badge `shouldFlag` decides.
final class TerminalBellEffectsTests: XCTestCase {
    func testSystemBellSettingOffStaysSilent() {
        // The "Play the macOS system bell sound" setting defaults to off; a bell then makes no sound.
        XCTAssertFalse(TerminalBellPolicy.effects(systemBell: false, appActive: true).beep)
        XCTAssertFalse(TerminalBellPolicy.effects(systemBell: false, appActive: false).beep)
    }

    func testSystemBellSettingOnBeeps() {
        XCTAssertTrue(TerminalBellPolicy.effects(systemBell: true, appActive: true).beep)
        XCTAssertTrue(TerminalBellPolicy.effects(systemBell: true, appActive: false).beep)
    }

    func testBackgroundAppAsksForAttention() {
        // The Dock icon bounces whatever the sound setting: the bell is the "needs you" signal.
        XCTAssertTrue(TerminalBellPolicy.effects(systemBell: false, appActive: false).requestAttention)
        XCTAssertTrue(TerminalBellPolicy.effects(systemBell: true, appActive: false).requestAttention)
    }

    func testActiveAppDoesNotAskForAttention() {
        XCTAssertFalse(TerminalBellPolicy.effects(systemBell: false, appActive: true).requestAttention)
        XCTAssertFalse(TerminalBellPolicy.effects(systemBell: true, appActive: true).requestAttention)
    }
}
