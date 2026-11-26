import AppKit
import SwiftUI

// Real ServiceFormView; fixture preferences, no monitors, no service control.
// --visible is owner-approved desktop QA; default stays transparent.
@main struct ServiceFormMenuHarness {
    @MainActor static func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.25)) }
    @MainActor static func check(_ value: Bool, _ name: String) {
        guard value else { fputs("FAIL: \(name)\n", stderr); exit(1) }
        print("PASS: \(name)"); fflush(stdout)
    }
    @MainActor static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
    @MainActor static func click(_ point: NSPoint, in window: NSWindow) {
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
        }
        settle()
    }
    @MainActor static func key(_ code: UInt16, _ text: String, in window: NSWindow) {
        NSApp.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: text, charactersIgnoringModifiers: text,
            isARepeat: false, keyCode: code)!)
        settle()
    }
    @MainActor static func shot(_ window: NSWindow, _ name: String) throws {
        guard CommandLine.arguments.contains("--visible"),
              let root = ProcessInfo.processInfo.environment["SERVICES_MENU_EVIDENCE"] else { return }
        let task = Process(); task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-o", "-l", String(window.windowNumber), root + "/" + name + ".png"]
        try task.run(); task.waitUntilExit()
        check(task.terminationStatus == 0, "composited window capture \(name)")
    }
    @MainActor static func main() throws {
        precondition(ProcessInfo.processInfo.environment["SERVICES_HUB_HOME_DIRECTORY"] != nil)
        let visible = CommandLine.arguments.contains("--visible")
        _ = NSApplication.shared
        NSApp.setActivationPolicy(visible ? .accessory : .prohibited)
        let defaults = ShotDefaults()
        defaults.set(VisualTheme.retro.rawValue, forKey: VisualTheme.defaultsKey)
        defaults.set(false, forKey: ThemePreferences.sweepDefaultsKey)
        let state = ServicesAppState(defaults: defaults, startService: { _ in fatalError("no service control") },
                                     stopService: { _ in fatalError("no service control") }, monitorsEnabled: false)
        let model = ServiceFormModel()
        let host = NSHostingView(rootView: ServiceFormView(model: model).environmentObject(state).defaultAppStorage(defaults).id("retro"))
        let window = NSWindow(contentRect: NSRect(x: 300, y: 200, width: 480, height: 600),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Services Hub — isolated dropdown QA"
        window.contentView = host
        window.alphaValue = visible ? 1 : 0
        window.center(); window.makeKeyAndOrderFront(nil)
        if visible { NSApp.activate(ignoringOtherApps: true) }
        defer { window.orderOut(nil); window.close() }
        settle()
        let anchors = descendants(host).filter { String(describing: type(of: $0)) == "Anchor" }
        check(anchors.count == 3, "real form contains Owner / If it stops / Check CRT anchors")
        // SwiftUI's backing subview order is not its visual row order.
        // Health Check is the lowest of the three controls in window space.
        let anchor = anchors.min { $0.convert($0.bounds, to: nil).minY < $1.convert($1.bounds, to: nil).minY }!
        guard let scroll = anchor.enclosingScrollView, let document = scroll.documentView else {
            fatalError("form anchor must live in real scroll viewport")
        }
        func place(_ nearTop: Bool) {
            let r = anchor.convert(anchor.bounds, to: document)
            let desired = nearTop ? r.minY - 16 : r.maxY - scroll.contentView.bounds.height + 24
            let y = min(max(0, desired), max(0, document.bounds.height - scroll.contentView.bounds.height))
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y)); scroll.reflectScrolledClipView(scroll.contentView)
            settle()
        }
        func open() {
            let point = anchor.convert(NSPoint(x: anchor.bounds.midX, y: anchor.bounds.midY), to: nil)
            click(point, in: window)
            check(window.childWindows?.count == 1, "pointer opens actual CRT child popup, not AX native menu")
        }
        place(false); open()
        let popup = window.childWindows!.first!
        check(window.convertToScreen(window.contentLayoutRect).contains(popup.frame), "real form popup stays inside visible window")
        try shot(window, "services-form-retro")
        try shot(popup, "services-form-retro-popup")
        key(125, "\u{f701}", in: window); key(36, "\r", in: window)
        check(model.healthType == .http, "pointer-open Down/Return writes synthetic health choice")
        check(window.childWindows?.isEmpty ?? true, "selection dismisses popup")
        open(); key(53, "\u{1b}", in: window)
        check(model.healthType == .http && (window.childWindows?.isEmpty ?? true), "Escape dismisses without mutation")
        open(); click(NSPoint(x: 10, y: 585), in: window)
        check(window.childWindows?.isEmpty ?? true, "outside click dismisses real form popup")
        place(true); open()
        let movedPopup = window.childWindows!.first!
        check(window.convertToScreen(window.contentLayoutRect).contains(movedPopup.frame), "scrolled form popup reanchors within viewport")
        try shot(movedPopup, "services-form-retro-scrolled-popup")
        key(53, "\u{1b}", in: window)
        defaults.set(VisualTheme.standard.rawValue, forKey: VisualTheme.defaultsKey)
        // ShotDefaults is in-memory and intentionally does not emit defaults
        // notifications. A fresh identity reads the other theme for this pass.
        host.rootView = ServiceFormView(model: model).environmentObject(state).defaultAppStorage(defaults).id("standard")
        settle(); settle()
        check(descendants(host).allSatisfy { String(describing: type(of: $0)) != "Anchor" }, "Standard form removes CRT presentation")
        try shot(window, "services-form-standard")
        check(state.managed.isEmpty, "fixture never loaded user manifests")
        print("PASS: real Services Hub form candidate; no installs, saves, services or live defaults")
    }
}
