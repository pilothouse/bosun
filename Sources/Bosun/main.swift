import AppKit

// libghostty global init must happen before any app/surface is created. A failure here is
// recorded (not fatal) so the app still boots a usable shell and surfaces the error in the
// terminal dock — see GhosttyApp.availability and issue #16.
GhosttyApp.shared.initializeRuntime()

// `BosunApplication.shared` is the first call, so the shared app is a BosunApplication.
let app = BosunApplication.shared as! BosunApplication
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
