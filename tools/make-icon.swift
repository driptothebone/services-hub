#!/usr/bin/env swift
// SUPERSEDED (1.1.0): the shipped icon is now the tic-tools kit's CRT icon,
// rendered by `swift run TicToolsThemeRender icons` in the suite repo and packed
// with `scripts/make_icns.py <services-hub.iconset> Resources/ServicesHubCRT.icns`.
// Do not run this script over Resources/ServicesHubCRT.icns; it is kept only as
// the history of the old glyph.
//
// Services Hub — app-icon generator (reproducible, no design tools needed).
//
// Renders the icon as pure CoreGraphics vector art at every required pixel size,
// so it's crisp from 16px (Finder list) to 1024px (Get Info). The motif mirrors
// the app itself: a stack of "service rows", each a status dot + name + on/off
// switch — the popover, distilled into one glyph.
//
//   swift tools/make-icon.swift /tmp/ServicesHub.iconset
//   iconutil -c icns /tmp/ServicesHub.iconset -o Resources/ServicesHub-legacy.icns
//
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let cs = CGColorSpaceCreateDeviceRGB()
func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: cs, components: [r, g, b, a])!
}
func rrect(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

/// Draw the icon into `ctx`, which is `S`×`S` pixels. All geometry is authored in a
/// 1024-unit design space and scaled by `k`, so every size is rendered from vectors.
func draw(into ctx: CGContext, side S: CGFloat) {
    let k = S / 1024.0
    func d(_ v: CGFloat) -> CGFloat { v * k }
    ctx.setAllowsAntialiasing(true)
    ctx.interpolationQuality = .high
    ctx.clear(CGRect(x: 0, y: 0, width: S, height: S))

    // --- Rounded-square tile (Big Sur grid: 824 art in a 1024 canvas) ---
    let tile = CGRect(x: d(100), y: d(100), width: d(824), height: d(824))
    let tilePath = rrect(tile, d(185))

    // Very soft contact shadow so the tile reads on light Finder backgrounds.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: d(-12)), blur: d(34), color: rgb(0, 0, 0, 0.18))
    ctx.addPath(tilePath); ctx.setFillColor(rgb(0, 0, 0, 1)); ctx.fillPath()
    ctx.restoreGState()

    // Diagonal indigo→blue gradient, clipped to the tile.
    ctx.saveGState()
    ctx.addPath(tilePath); ctx.clip()
    let grad = CGGradient(colorsSpace: cs,
                          colors: [rgb(0.36, 0.49, 1.00), rgb(0.16, 0.18, 0.72)] as CFArray,
                          locations: [0, 1])!
    ctx.drawLinearGradient(grad,
                           start: CGPoint(x: d(180), y: d(910)),
                           end: CGPoint(x: d(880), y: d(150)),
                           options: [])
    // Top sheen for the glossy app-tile feel.
    let sheen = CGGradient(colorsSpace: cs,
                           colors: [rgb(1, 1, 1, 0.20), rgb(1, 1, 1, 0.0)] as CFArray,
                           locations: [0, 1])!
    ctx.drawLinearGradient(sheen,
                           start: CGPoint(x: d(512), y: d(924)),
                           end: CGPoint(x: d(512), y: d(540)),
                           options: [])
    ctx.restoreGState()

    // 1px inner light stroke for crisp edge definition.
    ctx.saveGState()
    ctx.addPath(rrect(tile.insetBy(dx: d(3), dy: d(3)), d(183)))
    ctx.setStrokeColor(rgb(1, 1, 1, 0.16)); ctx.setLineWidth(d(4)); ctx.strokePath()
    ctx.restoreGState()

    // --- Three service rows: status dot + name bar + on/off switch ---
    let rowW: CGFloat = d(560), rowH: CGFloat = d(132), gap: CGFloat = d(56)
    let rowX = (S - rowW) / 2
    let total = rowH * 3 + gap * 2
    var bottom = (S - total) / 2          // bottom edge of the lowest row
    var rows: [CGRect] = []
    for _ in 0..<3 { rows.append(CGRect(x: rowX, y: bottom, width: rowW, height: rowH)); bottom += rowH + gap }

    let green = rgb(0.20, 0.80, 0.36)
    let amber = rgb(1.00, 0.62, 0.00)
    let dotTopToBottom = [green, amber, green]   // mostly-healthy hub

    for (i, r) in rows.enumerated() {
        let topIdx = 2 - i                        // rows[] is bottom→top
        let accent = dotTopToBottom[topIdx]
        let cy = r.midY

        // White card with a soft shadow.
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: d(-5)), blur: d(14), color: rgb(0, 0, 0, 0.16))
        ctx.addPath(rrect(r, d(36))); ctx.setFillColor(rgb(1, 1, 1, 0.98)); ctx.fillPath()
        ctx.restoreGState()

        // Status dot (with a soft glow halo).
        let dotR = d(28), dotC = CGPoint(x: r.minX + d(66), y: cy)
        ctx.setFillColor(accent.copy(alpha: 0.20)!)
        let halo = d(44)
        ctx.fillEllipse(in: CGRect(x: dotC.x - halo, y: dotC.y - halo, width: halo * 2, height: halo * 2))
        ctx.setFillColor(accent)
        ctx.fillEllipse(in: CGRect(x: dotC.x - dotR, y: dotC.y - dotR, width: dotR * 2, height: dotR * 2))

        // Name bar (suggests the service name).
        let name = CGRect(x: r.minX + d(116), y: cy - d(13), width: d(250), height: d(26))
        ctx.addPath(rrect(name, d(13))); ctx.setFillColor(rgb(0.80, 0.82, 0.88)); ctx.fillPath()

        // On/off switch, accent-colored, knob to the right (the "on" state).
        let pillW = d(112), pillH = d(60)
        let pill = CGRect(x: r.maxX - d(60) - pillW, y: cy - pillH / 2, width: pillW, height: pillH)
        ctx.addPath(rrect(pill, pillH / 2)); ctx.setFillColor(accent); ctx.fillPath()
        let knobR = pillH / 2 - d(9)
        let knobC = CGPoint(x: pill.maxX - pillH / 2, y: cy)
        ctx.setFillColor(rgb(1, 1, 1, 1))
        ctx.fillEllipse(in: CGRect(x: knobC.x - knobR, y: knobC.y - knobR, width: knobR * 2, height: knobR * 2))
    }
}

// --- Render every iconset size ---
let variants: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "ServicesHub.iconset"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
for (name, px) in variants {
    let S = CGFloat(px)
    guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8,
                              bytesPerRow: 0, space: cs,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        FileHandle.standardError.write(Data("context failed for \(name)\n".utf8)); continue
    }
    draw(into: ctx, side: S)
    guard let img = ctx.makeImage() else { continue }
    let url = URL(fileURLWithPath: "\(outDir)/\(name).png")
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { continue }
    CGImageDestinationAddImage(dest, img, nil)
    CGImageDestinationFinalize(dest)
}
print("wrote \(variants.count) PNGs to \(outDir)")
