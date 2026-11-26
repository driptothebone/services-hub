import AppKit

/// Makes the menu-bar popover behave like a native menu extra: it closes when
/// the user clicks anywhere outside Services Hub — another app's menu-bar item
/// included — or when another tic-tools app opens its own menu-bar panel.
///
/// `NSPopover.transient` alone misses both: another accessory app's status item
/// opens without deactivating us, so no event ever reaches this app.
/// - While the popover is open, a GLOBAL mouse-down monitor (no Accessibility
///   permission needed) closes it. Global monitors only see other apps' events,
///   so clicks in the popover, its Retro row menu, fields and sheets are untouched.
/// - Suite handshake: opening posts `com.tictools.menubar.panelDidOpen` with our
///   bundle id; the same notification from any other bundle id closes ours.
final class MenuBarPanelCoordinator {
    static let panelDidOpen = Notification.Name("com.tictools.menubar.panelDidOpen")

    /// The global-monitor seam (tests inject a recorder; never a real monitor).
    struct Monitors {
        var add: (@escaping () -> Void) -> Any?
        var remove: (Any) -> Void

        static let live = Monitors(
            add: { handler in
                NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { _ in
                    handler()
                }
            },
            remove: { NSEvent.removeMonitor($0) })
    }

    /// The suite-handshake seam: post an open, observe others' opens.
    struct Handshake {
        var post: (_ sender: String) -> Void
        var observe: (@escaping (_ sender: String?) -> Void) -> Any?
        var unobserve: (Any) -> Void

        static let live = Handshake(
            post: { sender in
                DistributedNotificationCenter.default().postNotificationName(
                    MenuBarPanelCoordinator.panelDidOpen, object: sender, userInfo: nil, deliverImmediately: true)
            },
            observe: { handler in
                DistributedNotificationCenter.default().addObserver(
                    forName: MenuBarPanelCoordinator.panelDidOpen, object: nil, queue: .main) { note in
                    handler(note.object as? String)
                }
            },
            unobserve: { DistributedNotificationCenter.default().removeObserver($0) })
    }

    let bundleID: String
    private let monitors: Monitors
    private let handshake: Handshake
    private let close: () -> Void
    private var monitor: Any?
    private var observer: Any?
    private(set) var isOpen = false

    init(bundleID: String = Bundle.main.bundleIdentifier ?? "com.local.servicesapp",
         monitors: Monitors = .live, handshake: Handshake = .live, close: @escaping () -> Void) {
        self.bundleID = bundleID
        self.monitors = monitors
        self.handshake = handshake
        self.close = close
        observer = handshake.observe { [weak self] sender in self?.otherPanelOpened(sender) }
    }

    deinit {
        if let monitor { monitors.remove(monitor) }
        if let observer { handshake.unobserve(observer) }
    }

    /// Only another app's announcement closes us; our own echo never does.
    static func shouldClose(forPanelOpenedBy sender: String?, ownBundleID: String) -> Bool {
        guard let sender, !sender.isEmpty else { return false }
        return sender != ownBundleID
    }

    var isMonitoring: Bool { monitor != nil }

    func panelDidOpen() {
        isOpen = true
        if monitor == nil {
            monitor = monitors.add { [weak self] in
                DispatchQueue.main.async { self?.requestClose() }
            }
        }
        handshake.post(bundleID)
    }

    /// Call from every close path (popover delegate); idempotent.
    func panelDidClose() {
        isOpen = false
        if let monitor { monitors.remove(monitor) }
        monitor = nil
    }

    private func otherPanelOpened(_ sender: String?) {
        guard isOpen, Self.shouldClose(forPanelOpenedBy: sender, ownBundleID: bundleID) else { return }
        requestClose()
    }

    private func requestClose() {
        guard isOpen else { return }
        close()
    }
}
