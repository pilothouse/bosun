import XCTest
@testable import Infrastructure

/// The pipes Bosun hands to its child processes don't leak into processes started some other way (a
/// terminal shell that libghostty forks), while `Process` children still read and write through them.
final class CloseOnExecPipeTests: XCTestCase {

    func testAProcessChildStillReadsAndWritesThroughThePipes() throws {
        let input = CloseOnExecPipe.make()
        let output = CloseOnExecPipe.make()
        input.fileHandleForWriting.write(Data("hello".utf8))
        try input.fileHandleForWriting.close()
        let cat = Process()
        cat.executableURL = URL(fileURLWithPath: "/bin/cat")
        cat.standardInput = input
        cat.standardOutput = output
        try cat.run()
        cat.waitUntilExit()
        XCTAssertEqual(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), "hello")
    }

    func testAPlainlySpawnedChildDoesNotInheritTheEnds() throws {
        let pipe = CloseOnExecPipe.make()
        let ends = [pipe.fileHandleForReading.fileDescriptor, pipe.fileHandleForWriting.fileDescriptor]
        XCTAssertEqual(try openInPlainlySpawnedChild(ends), [])
    }

    func testAFoundationPipeIsInheritedWhichIsWhatTheFixPrevents() throws {
        let pipe = Pipe()
        let ends = [pipe.fileHandleForReading.fileDescriptor, pipe.fileHandleForWriting.fileDescriptor]
        XCTAssertEqual(try openInPlainlySpawnedChild(ends), Set(ends))
    }

    /// Which of `descriptors` are open in a child started with `posix_spawn` and no close-on-exec default
    /// — the way a `fork` + `exec` keeps everything not marked close-on-exec. The child (perl) tries to
    /// adopt each number and prints the ones that exist; its stdout goes to a capture pipe.
    private func openInPlainlySpawnedChild(_ descriptors: [Int32]) throws -> Set<Int32> {
        let capture = Pipe()
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, capture.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        let script = #"for (@ARGV) { print "$_\n" if open(my $h, "<&=", $_) }"#
        let arguments = ["/usr/bin/perl", "-e", script] + descriptors.map(String.init)
        let argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        XCTAssertEqual(posix_spawn(&pid, "/usr/bin/perl", &actions, nil, argv, environ), 0)
        try capture.fileHandleForWriting.close()
        let listing = String(decoding: capture.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        var exitStatus: Int32 = 0
        waitpid(pid, &exitStatus, 0)
        return Set(listing.split(whereSeparator: \.isNewline).compactMap { Int32($0) })
    }
}
