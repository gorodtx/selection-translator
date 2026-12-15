// External source window for the viewer-layering snapshot scene. Its only output
// is the fixture PID and WindowServer ID to pass in TRANSLATOR_DEBUG_VIEWER_WINDOW.
import AppKit

let app = NSApplication.shared
app.setActivationPolicy(.regular)
guard let level = CommandLine.arguments.dropFirst().first.flatMap(Int.init),
      let screen = NSScreen.main else { exit(2) }
let window = NSPanel(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
window.level = NSWindow.Level(rawValue: level)
window.hidesOnDeactivate = false
window.backgroundColor = .darkGray
window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
window.orderFrontRegardless()
app.activate()
print(ProcessInfo.processInfo.processIdentifier, window.windowNumber)
fflush(stdout)
Timer.scheduledTimer(withTimeInterval: 90, repeats: false) { _ in NSApp.terminate(nil) }
app.run()
