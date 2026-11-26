import Foundation
import SwiftUI

/// Stored appearance settings, as Services Hub reads them through the vendored
/// tic-tools kit. Uses throwaway defaults suites only (ThrowawayDefaults, #42);
/// never the app's domain.
@main
struct ThemeSettingsTests {
    static var failures: [String] = []
    static var checks = 0

    static func check(_ condition: Bool, _ name: String) {
        checks += 1
        if !condition { failures.append(name) }
    }

    static func withDefaults(_ values: [String: Any], _ body: (UserDefaults) -> Void) {
        let (defaults, suite) = ThrowawayDefaults.make("ServicesHubThemeSettingsTests")
        defer { ThrowawayDefaults.remove(suite) }
        for (key, value) in values { defaults.set(value, forKey: key) }
        body(defaults)
    }

    static func main() {
        // The keys are the suite's shared ones, so a later shared settings
        // export (or another app's docs) addresses the same names.
        check(VisualTheme.defaultsKey == "visualTheme", "theme key is visualTheme")
        check(ThemePreferences.sweepDefaultsKey == "crtSweepEnabled", "sweep key is crtSweepEnabled")
        check(AccentChoice.defaultsKey == "accentColour", "accent key is accentColour")

        // A new user (Services Hub never stored a theme before 1.1.0): Retro,
        // sweep on, the app's colour.
        withDefaults([:]) { defaults in
            let prefs = ThemePreferences.resolve(defaults: defaults)
            check(prefs.theme == .retro, "missing theme defaults to Retro")
            check(prefs.crtSweepEnabled, "missing sweep defaults to on")
            check(prefs.accentChoice == .app, "missing accent defaults to the app colour")
        }

        // An existing choice is kept.
        withDefaults([VisualTheme.defaultsKey: "standard"]) { defaults in
            check(ThemePreferences.resolve(defaults: defaults).theme == .standard, "stored Standard is kept")
        }
        withDefaults([VisualTheme.defaultsKey: "retro"]) { defaults in
            check(ThemePreferences.resolve(defaults: defaults).theme == .retro, "stored Retro is kept")
        }
        withDefaults([AccentChoice.defaultsKey: "system", ThemePreferences.sweepDefaultsKey: false]) { defaults in
            let prefs = ThemePreferences.resolve(defaults: defaults)
            check(prefs.accentChoice == .system, "stored System accent is kept")
            check(!prefs.crtSweepEnabled, "stored sweep off is kept")
        }

        // Unknown or wrongly typed values fall back to the defaults.
        withDefaults([VisualTheme.defaultsKey: "neon", AccentChoice.defaultsKey: "purple",
                      ThemePreferences.sweepDefaultsKey: "yes"]) { defaults in
            let prefs = ThemePreferences.resolve(defaults: defaults)
            check(prefs.theme == .retro, "unknown theme falls back to Retro")
            check(prefs.accentChoice == .app, "unknown accent falls back to the app colour")
            check(prefs.crtSweepEnabled, "non-boolean sweep falls back to on")
        }
        withDefaults([VisualTheme.defaultsKey: 1]) { defaults in
            check(ThemePreferences.resolve(defaults: defaults).theme == .retro, "non-string theme falls back to Retro")
        }
        check(VisualTheme(storedValue: nil) == .retro, "nil stored theme is Retro")

        // The sweep only runs in Retro with the switch on and motion allowed.
        check(ThemePreferences.effectiveSweep(theme: .retro, crtSweepEnabled: true, reduceMotion: false), "sweep runs in Retro")
        check(!ThemePreferences.effectiveSweep(theme: .retro, crtSweepEnabled: true, reduceMotion: true), "Reduce Motion stops the sweep")
        check(!ThemePreferences.effectiveSweep(theme: .retro, crtSweepEnabled: false, reduceMotion: false), "switch off stops the sweep")
        check(!ThemePreferences.effectiveSweep(theme: .standard, crtSweepEnabled: true, reduceMotion: false), "no sweep in Standard")

        // Services Hub's brand: true yellow, darkened to 3:1 for light Standard.
        let brand = TicToolsBrand.servicesHub
        check(brand.accent.hex == "#FFE600", "accent is #FFE600")
        check(brand.standardAccent(dark: true).hex == "#FFE600", "dark Standard accent is the accent")
        check(brand.standardAccent(dark: false).hex == "#A69600", "light Standard accent is the kit's #A69600")
        check(brand.wordmark == "SERVICES-HUB" && brand.name == "Services Hub", "wordmark and name")

        // Standard tint: the app colour by default, nothing with "System accent".
        check(ThemePreferences.controlTint(brand: brand, theme: .standard, accentChoice: .system) == nil,
              "System accent leaves the native tint alone")
        check(ThemePreferences.controlTint(brand: brand, theme: .standard, accentChoice: .app) != nil,
              "App colour tints Standard controls")
        check(AppearanceSettingsSection<EmptyView>.accentPickerShows(stored: "system", theme: .retro) == .app,
              "Retro always shows App colour")

        // Status colours stay semantic: never the accent, in either theme.
        for tone in StatusTone.allCases {
            check(tone.retroShade != brand.accent, "status \(tone) is not the accent")
        }

        guard failures.isEmpty else {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            exit(1)
        }
        print("ThemeSettingsTests: PASS (\(checks) checks)")
    }
}
