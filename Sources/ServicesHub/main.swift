import AppKit

let app = NSApplication.shared
let delegate = ServicesAppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
