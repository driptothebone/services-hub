import AppKit
import SwiftUI

/// One entry of a row's "…" menu. `nil` title = a divider.
struct RowMenuItem: Identifiable {
    let id: Int
    let title: String?
    var destructive = false
    var enabled = true
    var action: () -> Void = {}

    static func divider(_ id: Int) -> Self { Self(id: id, title: nil) }
}

/// A row's "…" action menu. Standard keeps the native pull-down menu. Retro
/// draws the kit's drop-down look (square panel, accent hairline, pixel
/// marker on the lit row) in a borderless panel of its own, so it is never
/// clipped by the list's scroll view and never shows the system menu chrome.
struct RowActionMenu: View {
    let accessibilityLabel: String
    let items: [RowMenuItem]
    @Environment(\.visualTheme) private var theme

    var body: some View {
        if theme.isRetro {
            RetroRowMenuButton(accessibilityLabel: accessibilityLabel, items: items)
        } else {
            Menu {
                ForEach(items) { item in
                    if let title = item.title {
                        Button(title, role: item.destructive ? .destructive : nil, action: item.action)
                            .disabled(!item.enabled)
                    } else {
                        Divider()
                    }
                }
            } label: {
                Image(systemName: "ellipsis").font(.caption).foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(accessibilityLabel)
        }
    }
}

/// Three square pixels: the Retro "…" glyph.
private struct PixelEllipsis: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let unit = min(rect.height, rect.width / 5)
        for index in 0..<3 {
            path.addRect(CGRect(x: rect.minX + CGFloat(index) * 2 * unit, y: rect.midY - unit / 2,
                                width: unit, height: unit))
        }
        return path
    }
}

private struct RetroRowMenuButton: View {
    let accessibilityLabel: String
    let items: [RowMenuItem]
    @Environment(\.ticToolsBrand) private var brand
    @State private var anchor = NSView()
    @State private var hovering = false
    @State private var open = false

    var body: some View {
        Button {
            if open { RetroMenuPanelController.shared.close() } else { show() }
        } label: {
            PixelEllipsis()
                .fill(open || hovering ? brand.accentColor : CRTPalette.muted)
                .frame(width: 10, height: 2)
                .padding(.horizontal, 5)
                .padding(.vertical, 7)
                .background(open ? brand.accentColor.opacity(0.14) : Color.clear)
                .overlay(Rectangle().strokeBorder(open || hovering ? brand.accentColor : Color.clear, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opaqueCRTButton()
        .onHover { hovering = $0 }
        .background(AnchorRepresentable(view: anchor))
        .onKeyPress(.downArrow) { show(); return .handled }
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Shows the actions for this row")
    }

    private func show() {
        open = true
        RetroMenuPanelController.shared.show(items: items, brand: brand, anchor: anchor) { open = false }
    }
}

/// Hands the button's backing view to the panel controller for placement.
private struct AnchorRepresentable: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// The Retro menu list itself: also rendered by the screenshot harness.
struct RetroMenuPanel: View {
    let items: [RowMenuItem]
    let brand: TicToolsBrand
    var highlighted: Int?
    var choose: (RowMenuItem) -> Void = { _ in }
    var hover: (Int) -> Void = { _ in }

    var body: some View {
        let accent = brand.accentColor
        VStack(alignment: .leading, spacing: 0) {
            ForEach(items) { item in
                if let title = item.title {
                    let lit = item.id == highlighted && item.enabled
                    HStack(spacing: 7) {
                        PixelMarkerShape()
                            .fill(accent)
                            .frame(width: 4, height: 7)
                            .opacity(lit ? 1 : 0)
                        Text(title)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(!item.enabled ? CRTPalette.dim
                                             : item.destructive ? StatusTone.problem.color(in: .retro)
                                             : lit ? Color.primary : CRTPalette.muted)
                            .lineLimit(1)
                            .fixedSize()
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 8)
                    .padding(.trailing, 16)
                    .padding(.vertical, 4)
                    .background(lit ? accent.opacity(0.22) : Color.clear)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(accent).frame(width: 2).opacity(lit ? 1 : 0)
                    }
                    .contentShape(Rectangle())
                    .onHover { inside in if inside { hover(item.id) } }
                    .onTapGesture { if item.enabled { choose(item) } }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { if item.enabled { choose(item) } }
                } else {
                    Rectangle().fill(CRTPalette.controlLine).frame(height: 1)
                        .padding(.vertical, 3).padding(.horizontal, 6)
                }
            }
        }
        .padding(.vertical, 3)
        .frame(minWidth: 150, alignment: .leading)
        .fixedSize()
        .background(CRTPalette.panel)
        .background(CRTPalette.overlay)
        .overlay(Rectangle().strokeBorder(accent.opacity(0.85), lineWidth: 1))
        .environment(\.colorScheme, .dark)
    }
}

/// The kit's right-pointing pixel marker (4×7), redrawn app-side.
private struct PixelMarkerShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let unit = rect.height / 7
        for column in 0..<4 {
            let inset = CGFloat(column) * unit
            path.addRect(CGRect(x: rect.minX + inset, y: rect.minY + inset, width: unit,
                                height: rect.height - 2 * inset))
        }
        return path
    }
}

/// Owns the one open Retro row menu: a borderless, non-activating panel
/// placed under the "…" button. Arrow keys move, Return/Space choose, Escape
/// or any click outside closes it, as does the parent window going away.
final class RetroMenuPanelController {
    static let shared = RetroMenuPanelController()
    /// Posted around an open menu so a transient popover can stay open while
    /// its row menu (a separate window) takes the click.
    static let didOpen = Notification.Name("ServicesHub.RetroMenuDidOpen")
    static let didClose = Notification.Name("ServicesHub.RetroMenuDidClose")

    /// Never key: the row's window (or the menu-bar popover) keeps focus and
    /// the keyboard reaches the menu through a local event monitor.
    private final class MenuPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    /// A click on a non-key panel must act at once, not just focus it.
    private final class FirstClickHostingView: NSHostingView<AnyView> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private var panel: MenuPanel?
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []
    private var items: [RowMenuItem] = []
    private var brand: TicToolsBrand = .servicesHub
    private var highlighted: Int?
    private var onClose: (() -> Void)?
    private var host: FirstClickHostingView?

    func show(items: [RowMenuItem], brand: TicToolsBrand, anchor: NSView, onClose: @escaping () -> Void) {
        close()
        guard let parent = anchor.window else { onClose(); return }
        self.items = items
        self.brand = brand
        self.onClose = onClose
        highlighted = nil

        let host = FirstClickHostingView(rootView: content())
        let size = host.fittingSize
        let anchorRect = parent.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        var origin = NSPoint(x: anchorRect.maxX - size.width, y: anchorRect.minY - 3 - size.height)
        if let screen = parent.screen?.visibleFrame {
            origin.x = min(max(origin.x, screen.minX + 4), screen.maxX - size.width - 4)
            if origin.y < screen.minY + 4 { origin.y = anchorRect.maxY + 3 }
        }
        let panel = MenuPanel(contentRect: NSRect(origin: origin, size: size),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.becomesKeyOnlyIfNeeded = true
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentView = host
        panel.setAccessibilityRole(.menu)
        self.host = host
        self.panel = panel
        NotificationCenter.default.post(name: Self.didOpen, object: nil)
        parent.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
        watch(parent)
    }

    func close() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
        let wasOpen = panel != nil
        panel = nil
        host = nil
        if wasOpen { NotificationCenter.default.post(name: Self.didClose, object: nil) }
        let callback = onClose
        onClose = nil
        callback?()
    }

    private func content() -> AnyView {
        AnyView(RetroMenuPanel(items: items, brand: brand, highlighted: highlighted,
                               choose: { [weak self] in self?.choose($0) },
                               hover: { [weak self] in self?.highlight($0) }))
    }

    private func highlight(_ id: Int?) {
        highlighted = id
        host?.rootView = content()
    }

    private func choose(_ item: RowMenuItem) {
        close()
        // After the panel is gone, so an action that opens a sheet or an
        // alert never fights the menu for key status.
        DispatchQueue.main.async { item.action() }
    }

    private var choosable: [RowMenuItem] { items.filter { $0.title != nil && $0.enabled } }

    private func move(_ step: Int) {
        let ids = choosable.map(\.id)
        guard !ids.isEmpty else { return }
        let current = highlighted.flatMap(ids.firstIndex) ?? (step > 0 ? -1 : ids.count)
        highlight(ids[min(ids.count - 1, max(0, current + step))])
    }

    private func watch(_ parent: NSWindow) {
        let clicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, let panel = self.panel else { return event }
            if event.window !== panel { self.close() }
            return event
        }
        let keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel != nil else { return event }
            switch event.keyCode {
            case 125: self.move(1); return nil              // down
            case 126: self.move(-1); return nil             // up
            case 36, 76, 49:                                // return, enter, space
                if let id = self.highlighted, let item = self.choosable.first(where: { $0.id == id }) { self.choose(item) }
                return nil
            case 53: self.close(); return nil               // escape
            default: return event
            }
        }
        let outside = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.close()
        }
        monitors = [clicks, keys, outside].compactMap { $0 }
        let center = NotificationCenter.default
        for name in [NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification, NSWindow.didMoveNotification] {
            observers.append(center.addObserver(forName: name, object: parent, queue: .main) { [weak self] _ in self?.close() })
        }
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.close()
        })
    }
}

/// Inline rename for a list row or a scan result: Return saves, Escape
/// cancels, an empty name restores the original. Display only.
struct InlineRenameField: View {
    let commit: (String?) -> Void
    let cancel: () -> Void
    @State private var draft: String
    @FocusState private var focused: Bool

    init(current: String, commit: @escaping (String?) -> Void, cancel: @escaping () -> Void) {
        self.commit = commit
        self.cancel = cancel
        _draft = State(initialValue: current)
    }

    var body: some View {
        TextField("Display name", text: $draft)
            .textFieldStyle(.themed)
            .font(.subheadline)
            .controlSize(.small)
            .frame(maxWidth: 240)
            .focused($focused)
            .onSubmit { commit(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : draft) }
            .onExitCommand(perform: cancel)
            .onAppear { focused = true }
            .help("Return saves · Escape cancels · empty restores the original name")
            .accessibilityLabel("Display name")
    }
}
