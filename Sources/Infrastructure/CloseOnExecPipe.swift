import Foundation

// `Process` exists only on macOS; on iOS nothing here spawns a child.
#if os(macOS)

/// A `Pipe` whose two ends close on exec. Foundation's `Pipe()` leaves them inheritable, and libghostty
/// starts every terminal's shell with a plain `fork` + `exec` that keeps whatever the app has open: a
/// shell started while a git read or an agent-tap poll had its pipe open kept the write end for the
/// shell's lifetime, so the reader never saw end of file. `Process` still hands the ends to its own child,
/// because it duplicates them onto the child's stdin/stdout, and a duplicate doesn't carry the flag.
///
/// A fork that lands between `pipe()` and the `fcntl` calls below can still copy the ends; that window is
/// a few instructions instead of the whole launch.
enum CloseOnExecPipe {
    static func make() -> Pipe {
        let pipe = Pipe()
        for descriptor in [pipe.fileHandleForReading.fileDescriptor, pipe.fileHandleForWriting.fileDescriptor] {
            let flags = fcntl(descriptor, F_GETFD)
            if flags >= 0 { _ = fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) }
        }
        return pipe
    }
}
#endif
