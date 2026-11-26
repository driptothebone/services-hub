import Foundation

// "Show in Dock" / "Show in menu bar": independent choices, new-install
// defaults and the migration from the pre-1.3.3 `ui.showMenuBarIcon` switch.
// In-memory defaults only: never the app's domain, nothing written to disk
// (a removed real suite still leaves an empty plist in ~/Library/Preferences).
private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = NSNumber(value: value) }
    override func removeObject(forKey key: String) { values[key] = nil }
}

@main
struct AppPresenceTests {
    static var checks = 0
    static var failures: [String] = []
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !condition() { failures.append(message) }
    }

    static func withSuite(_ body: (UserDefaults) -> Void) { body(MemoryDefaults()) }

    static func main() {
        let dock = AppPresence.showInDockKey, menuBar = AppPresence.showInMenuBarKey
        let legacy = AppPresence.legacyShowMenuBarIconKey
        expect(dock == "ui.showInDock" && menuBar == "ui.showInMenuBar", "stored keys")
        expect(legacy == "ui.showMenuBarIcon", "legacy key is the 1.3.2 switch")

        // Defaults for a new install: menu bar on, Dock off, nothing written.
        expect(AppPresence.newInstall == AppPresence(showInDock: false, showInMenuBar: true), "new-install defaults")
        withSuite { d in
            let p = AppPresence.load(from: d)
            expect(p.showInMenuBar && !p.showInDock, "missing keys → menu bar on, Dock off")
            expect(d.object(forKey: dock) == nil && d.object(forKey: menuBar) == nil,
                   "an untouched install writes nothing (keeps following the defaults)")
        }

        // Every combination is valid, and neither switch changes the other.
        let menuOnly = AppPresence.newInstall
        let neither = AppPresence(showInDock: false, showInMenuBar: false)
        let dockOnly = AppPresence(showInDock: true, showInMenuBar: false)
        expect(menuOnly.settingShowInMenuBar(false) == neither, "menu bar off leaves Dock off")
        expect(dockOnly.settingShowInDock(false) == neither, "Dock off leaves menu bar off")
        let both = menuOnly.settingShowInDock(true)
        expect(both.showInDock && both.showInMenuBar, "both on is allowed")
        expect(both.settingShowInDock(false) == menuOnly, "Dock off with menu bar on leaves the menu bar alone")
        expect(both.settingShowInMenuBar(false) == dockOnly, "menu bar off with Dock on leaves the Dock alone")
        expect(menuOnly.settingShowInMenuBar(true) == menuOnly, "setting the current value is a no-op")
        expect(!neither.showInDock && !neither.showInMenuBar, "both off is valid")
        for start in [menuOnly, dockOnly, both, neither] {
            for dockOn in [false, true] {
                for menuOn in [false, true] {
                    let a = start.settingShowInDock(dockOn).settingShowInMenuBar(menuOn)
                    let b = start.settingShowInMenuBar(menuOn).settingShowInDock(dockOn)
                    expect(a == AppPresence(showInDock: dockOn, showInMenuBar: menuOn), "requested pair (Dock first)")
                    expect(a == b, "independent switches commute")
                }
            }
        }

        // Migration, legacy on: the menu-bar icon without a Dock icon (= defaults).
        withSuite { d in
            d.set(true, forKey: legacy)
            let p = AppPresence.load(from: d)
            expect(p == AppPresence(showInDock: false, showInMenuBar: true), "legacy on → menu bar on, Dock off")
            expect(d.object(forKey: dock) as? Bool == false && d.object(forKey: menuBar) as? Bool == true,
                   "legacy on is written into the two settings")
            expect(d.object(forKey: legacy) == nil, "legacy key is dropped after migrating")
            expect(AppPresence.load(from: d) == p, "migration is stable on the next launch")
        }
        // Migration, legacy off: a Dock app without the menu-bar icon.
        withSuite { d in
            d.set(false, forKey: legacy)
            let p = AppPresence.load(from: d)
            expect(p == AppPresence(showInDock: true, showInMenuBar: false), "legacy off → Dock on, menu bar off")
            expect(d.object(forKey: dock) as? Bool == true && d.object(forKey: menuBar) as? Bool == false,
                   "legacy off is written into the two settings")
            expect(d.object(forKey: legacy) == nil, "legacy key is dropped after migrating")
            expect(AppPresence.load(from: d) == p, "migration is stable on the next launch")
        }
        // `defaults write … -int 0` stores a number; it reads as off, like -bool NO.
        withSuite { d in
            d.set(NSNumber(value: 0), forKey: legacy)
            expect(AppPresence.load(from: d) == AppPresence(showInDock: true, showInMenuBar: false), "legacy 0 → Dock only")
        }
        // Unknown legacy value → defaults (and the junk key is dropped).
        withSuite { d in
            d.set("no", forKey: legacy)
            expect(AppPresence.load(from: d) == AppPresence.newInstall, "non-Bool legacy value → defaults")
            expect(d.object(forKey: legacy) == nil, "unknown legacy value is dropped")
        }
        // New settings win over a stale legacy key.
        withSuite { d in
            d.set(true, forKey: dock)
            d.set(true, forKey: menuBar)
            d.set(false, forKey: legacy)
            let p = AppPresence.load(from: d)
            expect(p.showInDock && p.showInMenuBar, "stored new settings win over the legacy key")
            expect(d.object(forKey: legacy) == nil, "stale legacy key is dropped")
        }
        // Unknown new values → defaults; a stored both-off pair remains untouched.
        withSuite { d in
            d.set("yes", forKey: dock)
            d.set("maybe", forKey: menuBar)
            expect(AppPresence.load(from: d) == AppPresence.newInstall, "non-Bool new values → defaults")
        }
        withSuite { d in
            d.set(false, forKey: dock)
            d.set(false, forKey: menuBar)
            expect(AppPresence.load(from: d) == neither, "stored both-off survives launch")
            expect(d.object(forKey: menuBar) as? Bool == false, "both-off is not repaired")
        }
        // Save → load round trip for every reachable state.
        for p in [menuOnly, dockOnly, both, neither] {
            withSuite { d in
                p.save(to: d)
                expect(AppPresence.load(from: d) == p, "round trip \(p)")
            }
        }

        if failures.isEmpty {
            print("AppPresenceTests: PASS (\(checks) checks)")
        } else {
            for failure in failures { print("FAIL: \(failure)") }
            print("AppPresenceTests: \(failures.count) of \(checks) checks FAILED")
            exit(1)
        }
    }
}
