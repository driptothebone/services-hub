import AppKit
import SwiftUI

/// What the menu-bar icon looks like: the theme picks the artwork, the
/// "Coloured menu-bar icon" switch (Settings › Appearance, on by default) picks
/// Services Hub yellow over a one-colour template. Colour applies to the
/// Retro pixel artwork only; Standard is always the system's template glyph
/// (as in Voice Hub).
struct MenuBarIconStyle: Equatable {
    static let colouredDefaultsKey = "ui.colouredMenuBarIcon"
    let theme: VisualTheme
    let coloured: Bool
    var usesColour: Bool { theme.isRetro && coloured }

    /// A missing or unknown stored theme is Retro (the kit's rule); a missing
    /// colour switch is on.
    static func resolve(defaults: UserDefaults) -> Self {
        Self(theme: ThemePreferences.resolve(defaults: defaults).theme,
             coloured: defaults.object(forKey: colouredDefaultsKey) as? Bool ?? true)
    }
}

/// The menu-bar icon. Static in both themes: no animation, no status lights
/// (status lives in the popover, dashboard and widget).
/// - Standard: the stacked-servers glyph, a monochrome template image.
/// - Retro: the server stack from the app icon artwork (`TicToolsLogo
///   .serverStack`, glyph only, no TV frame), inset one point into the
///   18-point cell. One sprite pixel = 1pt = 2×2 device pixels on Retina, so
///   the real-size icon is exactly the zoomed drawing, never resampled.
enum MenuBarIcon {
    static let side = 18

    static func image(_ style: MenuBarIconStyle) -> NSImage {
        style.theme.isRetro ? retroImage(coloured: style.usesColour) : standardImage()
    }

    /// Today's stacked servers: two rounded bars, without the status LEDs.
    static func standardImage() -> NSImage {
        let size = NSSize(width: side, height: side)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            let w: CGFloat = 12
            let h: CGFloat = 4
            let x = rect.midX - w / 2
            for row in 0..<2 {
                let y = rect.midY - h - 1 + CGFloat(row) * (h + 2)
                NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: 1, yRadius: 1).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Services Hub"
        return image
    }

    /// One filled square per sprite cell. Template: every lit cell is ink
    /// except the near-black cut-outs (`E`, the drive slots), which become
    /// holes so the units still read as servers in one colour.
    struct Cell: Equatable { let x: Int; let y: Int; let color: NSColor? }

    static func retroCells(coloured: Bool) -> [Cell] {
        TicToolsLogo.serverStack.cells().compactMap { cell in
            if coloured {
                let s = cell.shade
                return Cell(x: cell.x + 1, y: cell.y + 1,
                            color: NSColor(srgbRed: CGFloat(s.r) / 255, green: CGFloat(s.g) / 255, blue: CGFloat(s.b) / 255, alpha: 1))
            }
            return cell.key == "E" ? nil : Cell(x: cell.x + 1, y: cell.y + 1, color: nil)
        }
    }

    static func retroImage(coloured: Bool) -> NSImage {
        let cells = retroCells(coloured: coloured)
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { _ in
            NSGraphicsContext.current?.shouldAntialias = false
            for cell in cells {
                (cell.color ?? .black).setFill()
                NSRect(x: cell.x, y: cell.y, width: 1, height: 1).fill(using: .copy)
            }
            return true
        }
        image.isTemplate = !coloured
        image.accessibilityDescription = "Services Hub"
        return image
    }
}
