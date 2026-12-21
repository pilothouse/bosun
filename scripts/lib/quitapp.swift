// quitapp <pid> — send the app with that pid a Quit Apple event, the way the Dock's and Activity
// Monitor's "Quit" do (NSRunningApplication.terminate). Prints "sent" or "refused"; exit 2 for no app.
import AppKit

guard CommandLine.arguments.count == 2, let pid = pid_t(CommandLine.arguments[1]) else {
    FileHandle.standardError.write(Data("usage: quitapp <pid>\n".utf8))
    exit(1)
}
guard let app = NSRunningApplication(processIdentifier: pid) else {
    print("no app")
    exit(2)
}
print(app.terminate() ? "sent" : "refused")
