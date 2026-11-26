import AppKit
import SwiftUI

// Headless render of the dashboard inside a REAL NSWindow, title bar and
// traffic lights included, so the Retro window chrome can be compared with
// Visualizer's. Also writes the menu-bar icon sheet. Fixture state only: the
// app state is built with no-op start/stop and monitors disabled; the window
// is never ordered on screen.
//
// Usage: window-shots <output-dir> <prefix> <font.ttf|->

let arguments = CommandLine.arguments
guard arguments.count >= 4 else { exit(2) }
let outputDirectory = arguments[1]
let prefix = arguments[2]
/// The icon sheet keeps the brief's fixed name; window shots take the prefix.
if arguments[3] != "-" { _ = TicToolsPixelFont.register(at: URL(fileURLWithPath: arguments[3])) }

func write(_ rep: NSBitmapImageRep, _ name: String) {
    let path = (outputDirectory as NSString).appendingPathComponent("\(prefix)-\(name).png")
    try? FileManager.default.createDirectory(atPath: outputDirectory, withIntermediateDirectories: true)
    if let data = rep.representation(using: .png, properties: [:]) {
        try? data.write(to: URL(fileURLWithPath: path))
        print("wrote \(path)")
    }
}

/// Visualizer's detail window is a SwiftUI `Window` scene: a full-size
/// content view under a transparent title bar, title hidden (VisualizerTheme
/// `VisualizerWindowChrome`). Reproduced here as the reference frame.
struct VisualizerReferenceChrome: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { let v = NSView(); apply(v); return v }
    func updateNSView(_ nsView: NSView, context: Context) { apply(nsView) }
    private func apply(_ view: NSView) {
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.backgroundColor = NSColor(CRTPalette.floor)
        }
    }
}

@MainActor
func renderWindow(_ window: NSWindow, name: String, appearance: NSAppearance?) {
    window.appearance = appearance
    window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
    for _ in 0..<4 {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    }
    guard let frameView = window.contentView?.superview else { return }
    let size = frameView.bounds.size
    guard let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
    rep.size = size
    frameView.cacheDisplay(in: frameView.bounds, to: rep)
    write(rep, name)
}

@MainActor
func run() {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let defaults = ShotDefaults()
    let state = ServicesAppState(defaults: defaults, startService: { _ in }, stopService: { _ in },
                                 monitorsEnabled: false)
    state.launchAtLogin = false
    for theme in [VisualTheme.retro, .standard] {
        defaults.set(theme.rawValue, forKey: VisualTheme.defaultsKey)
        let looks: [(String, NSAppearance?)] = theme.isRetro
            ? [("retro", NSAppearance(named: .aqua))]
            : [("standard-light", NSAppearance(named: .aqua)), ("standard-dark", NSAppearance(named: .darkAqua))]
        for (look, appearance) in looks {
            #if WINDOW_FACTORY
            let window = MainWindowController.makeWindow(appState: state, appStorage: defaults)
            #else
            let hosting = NSHostingController(rootView: MainWindowView().environmentObject(state)
                .defaultAppStorage(defaults))
            let window = NSWindow(contentViewController: hosting)
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.title = "Services Hub"
            window.setContentSize(NSSize(width: 620, height: 420))
            #endif
            for (label, size) in [("default", NSSize(width: 520, height: 500)),
                                  ("minimum", NSSize(width: 520, height: 400))] {
                state.dashboardShowsSettings = false
                window.setContentSize(size)
                renderWindow(window, name: "window-dashboard-\(label)-\(look)", appearance: appearance)
                FileHandle.standardError.write("geometry \(look) \(label): content=\(window.contentView!.bounds.size), layout=\(window.contentLayoutRect.size), frame=\(window.frame.size), minimum=\(window.contentMinSize)\n".data(using: .utf8)!)
                precondition(window.contentView!.bounds.size == size, "Dashboard content geometry drift")
                precondition(window.contentMinSize == NSSize(width: 520, height: 400), "Dashboard minimum drift")
                state.dashboardShowsSettings = true
                for page in SettingsPage.allCases {
                    state.settingsPage = page
                    window.setContentSize(size)
                    renderWindow(window, name: "window-settings-\(page.rawValue)-\(label)-\(look)", appearance: appearance)
                    precondition(window.contentView!.bounds.size == size, "Settings content geometry drift")
                    precondition(window.contentMinSize == NSSize(width: 520, height: 400), "Settings minimum drift")
                }
            }
            state.dashboardShowsSettings = false
            window.close()
            if theme.isRetro {
                let reference = NSHostingController(rootView: MainWindowView().environmentObject(state)
                    .background(VisualizerReferenceChrome()).defaultAppStorage(defaults))
                let refWindow = NSWindow(contentViewController: reference)
                refWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
                refWindow.title = "Visualizer reference"
                refWindow.setContentSize(NSSize(width: 620, height: 420))
                renderWindow(refWindow, name: "window-visualizer-reference-retro", appearance: appearance)
                refWindow.close()
            }
        }
    }
}

#if MENU_BAR_ICON
/// The menu-bar icon sheet: Standard and Retro × coloured and plain, on a
/// light and a dark menu bar, at real size (18pt = 36px on Retina) and 4×.
/// Template images are tinted the way the menu bar tints them.
@MainActor
func renderIconSheet() {
    let rows: [(String, MenuBarIconStyle)] = [
        ("Standard · coloured on (Retro-only, so template)", MenuBarIconStyle(theme: .standard, coloured: true)),
        ("Standard · coloured off", MenuBarIconStyle(theme: .standard, coloured: false)),
        ("Retro · coloured on (default)", MenuBarIconStyle(theme: .retro, coloured: true)),
        ("Retro · coloured off", MenuBarIconStyle(theme: .retro, coloured: false)),
    ]
    let bars: [(String, NSColor, NSColor)] = [
        ("light bar", NSColor(srgbRed: 0.93, green: 0.93, blue: 0.93, alpha: 1), .black),
        ("dark bar", NSColor(srgbRed: 0.15, green: 0.15, blue: 0.16, alpha: 1), .white),
    ]
    let labelWidth: CGFloat = 230, cell: CGFloat = 130, header: CGFloat = 40, rowHeight: CGFloat = 104
    let size = NSSize(width: labelWidth + cell * 4, height: header + rowHeight * CGFloat(rows.count))
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.white.setFill()
    NSRect(origin: .zero, size: size).fill()
    func text(_ string: String, _ point: NSPoint, size: CGFloat = 12, color: NSColor = .black) {
        (string as NSString).draw(at: point, withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: .medium),
                                                               .foregroundColor: color])
    }
    func tinted(_ image: NSImage, _ color: NSColor) -> NSImage {
        guard image.isTemplate else { return image }
        return NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }
    let columns = [("real size", 0), ("real size", 1), ("4× zoom", 0), ("4× zoom", 1)]
    for (index, column) in columns.enumerated() {
        text("\(column.0) · \(bars[column.1].0)", NSPoint(x: labelWidth + CGFloat(index) * cell + 8, y: size.height - 26), size: 11)
    }
    for (rowIndex, row) in rows.enumerated() {
        let y = size.height - header - CGFloat(rowIndex + 1) * rowHeight
        text(row.0, NSPoint(x: 12, y: y + rowHeight / 2 - 8))
        let image = MenuBarIcon.image(row.1)
        for (index, column) in columns.enumerated() {
            let bar = bars[column.1]
            let x = labelWidth + CGFloat(index) * cell
            let barRect = NSRect(x: x + 6, y: y + 8, width: cell - 12, height: rowHeight - 16)
            bar.1.setFill()
            barRect.fill()
            let side: CGFloat = column.0 == "4× zoom" ? 72 : 18
            let target = NSRect(x: barRect.midX - side / 2, y: barRect.midY - side / 2, width: side, height: side)
            NSGraphicsContext.current?.imageInterpolation = .none
            tinted(image, bar.2).draw(in: target)
        }
    }
    NSGraphicsContext.restoreGraphicsState()
    let path = (outputDirectory as NSString).appendingPathComponent(prefix == "after" ? "menubar-icon-sheet.png" : "\(prefix)-menubar-icon-sheet.png")
    if let data = rep.representation(using: .png, properties: [:]) {
        try? data.write(to: URL(fileURLWithPath: path))
        print("wrote \(path)")
    }
}
#endif

MainActor.assumeIsolated {
    run()
    #if MENU_BAR_ICON
    renderIconSheet()
    #endif
}
