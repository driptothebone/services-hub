import Foundation

// MARK: - suite theme kit
//
// One look for every suite app (Visualizer, Voice Hub, Snippet Bar,
// Services Hub). Retro CRT is the brand and the DEFAULT; Standard is the plain
// macOS look and is opt-in in Settings. The apps differ only by their brand:
// accent colour, wordmark text and logo (`TicToolsBrand`).
//
// Based on Visualizer's and Voice Hub's `RetroTheme.swift`. Titles use a
// three-shade edge fade (`RetroTitlePixels`). Rules that every file keeps:
//
// - Standard is the native Mac look: every hook draws nothing or passes the
//   system value. The one thing it changes is the controls' tint: the app's
//   colour by default (light mode darkens a pale accent to 3:1 on white),
//   or the system accent when the owner picks "System accent" in Settings;
//   then an app in Standard looks exactly as it would without the kit.
// - Theme-dependent VALUES go on unconditional modifiers, and decoration lives
//   in overlays/backgrounds. A themed view never swaps its view tree, so
//   switching theme never resets state.
// - Decoration never takes input (`allowsHitTesting(false)`) and is hidden
//   from VoiceOver.
// - Status colours are semantic (`StatusTone`) and never the accent. The
//   accent is brand / focus / active-control chrome only. Retro status tones
//   stay ≥ 12 CIEDE2000 from every accent and each has its own glyph.
// - Retro has no native-looking leftovers; Standard is always the real
//   native control.
// - The Retro title is drawn on the 1x point grid at every scale to keep
//   its chunky fade: on Retina, the 1x title is scaled 2×2.
// - Each app's Retro window background is its own (`CRTBackdropStyle`):
//   Visualizer's and Voice Hub's exactly as shipped, new apps Visualizer's
//   shape and strength in their accent. The style sheet (`TicToolsThemeRender stylesheet`) is the
//   reference every app follows; an app supplies only accent, logo and name.
//
// Apps vendor a copy of this folder so each still builds alone;
// `scripts/check_theme_kit_drift.py` compares a copy against `version` and the
// kit's content hash.

public enum TicToolsThemeKit {
    /// Bumped on every change to this folder. The drift check reads this line.
    public static let version = "1.2.9"
}
