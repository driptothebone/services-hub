import AppKit

// Menu-bar close behaviour with recorder seams only: no real global event
// monitor, no distributed notification, no popover.
@main
struct MenuBarPanelTests {
    static var checks = 0
    static var failures: [String] = []
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !condition() { failures.append(message) }
    }

    final class Recorder {
        var added: [Int] = []
        var removed: [Int] = []
        var handlers: [Int: () -> Void] = [:]
        var posted: [String] = []
        var observer: ((String?) -> Void)?
        var unobserved = 0
        var closes = 0
        var next = 0
    }

    static func make(_ r: Recorder, bundle: String = "com.local.servicesapp") -> MenuBarPanelCoordinator {
        MenuBarPanelCoordinator(
            bundleID: bundle,
            monitors: .init(add: { handler in
                r.next += 1; r.added.append(r.next); r.handlers[r.next] = handler; return r.next
            }, remove: { token in r.removed.append(token as! Int); r.handlers[token as! Int] = nil }),
            handshake: .init(post: { r.posted.append($0) },
                             observe: { r.observer = $0; return "observer-token" },
                             unobserve: { _ in r.unobserved += 1 }),
            close: { r.closes += 1 })
    }

    static func drainMain() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }

    static func main() {
        let own = "com.local.servicesapp"
        expect(!MenuBarPanelCoordinator.shouldClose(forPanelOpenedBy: own, ownBundleID: own), "our own echo never closes us")
        expect(!MenuBarPanelCoordinator.shouldClose(forPanelOpenedBy: nil, ownBundleID: own), "an anonymous post is ignored")
        expect(!MenuBarPanelCoordinator.shouldClose(forPanelOpenedBy: "", ownBundleID: own), "an empty sender is ignored")
        expect(MenuBarPanelCoordinator.shouldClose(forPanelOpenedBy: "com.example.visualizer", ownBundleID: own), "another app's panel closes ours")
        expect(MenuBarPanelCoordinator.panelDidOpen.rawValue == "com.tictools.menubar.panelDidOpen", "suite notification name")

        let r = Recorder()
        var coordinator: MenuBarPanelCoordinator? = make(r)
        expect(r.observer != nil && r.added.isEmpty, "handshake observed for the app's life; no monitor while closed")
        r.observer?("com.example.visualizer")
        expect(r.closes == 0, "another panel opening while ours is closed does nothing")

        coordinator!.panelDidOpen()
        expect(r.added == [1] && coordinator!.isMonitoring, "opening installs one global monitor")
        expect(r.posted == [own], "opening announces our bundle id")
        coordinator!.panelDidOpen()
        expect(r.added == [1], "a repeated open never stacks monitors")
        r.observer?(own)
        expect(r.closes == 0, "our own announcement (delivered back to us) is ignored")
        r.handlers[1]?()
        drainMain()
        expect(r.closes == 1, "a click in another app closes the popover")
        coordinator!.panelDidClose()
        expect(r.removed == [1] && !coordinator!.isMonitoring, "closing removes the monitor")
        coordinator!.panelDidClose()
        expect(r.removed == [1], "close is idempotent")

        coordinator!.panelDidOpen()
        r.observer?("com.example.voicehub")
        expect(r.closes == 2, "another tic-tools panel opening closes ours")
        coordinator!.panelDidClose()
        expect(r.removed == [1, 2], "each open's monitor is removed")

        // A late monitor callback after close must not close anything.
        coordinator!.panelDidOpen()
        let late = r.handlers[3]
        coordinator!.panelDidClose()
        late?()
        drainMain()
        expect(r.closes == 2, "a callback racing a close is a no-op")

        coordinator!.panelDidOpen()
        coordinator = nil
        expect(r.removed.last == 4 && r.unobserved == 1, "teardown removes the monitor and the handshake observer")

        if failures.isEmpty { print("MenuBarPanelTests: PASS (\(checks) checks)") }
        else { failures.forEach { fputs("FAIL: \($0)\n", stderr) }; exit(1) }
    }
}
