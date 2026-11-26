import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// #42: Mac test runs left their throwaway preferences suites behind as real
/// files in ~/Library/Preferences. The one helper every test uses
/// (`ThrowawayDefaults`) leaves none, and on macOS never puts one in
/// `~/Library/Preferences`. Runs in scripts/test-cooperative.sh; the
/// child-process check takes about 20 s.
@main
struct ThrowawayDefaultsTests {
    static var failures: [String] = []
    static var checks = 0
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !condition() { failures.append(message) }
    }

    /// Runs one check function; a thrown error is a failure of that check.
    static func run(_ name: String, _ body: () throws -> Void) {
        do { try body() } catch { failures.append("\(name): \(error)") }
    }

    struct Failed: Error, CustomStringConvertible { let description: String }

    /// Folders the checks made; removed at the end of the run.
    static var bases: [String] = []

    /// A valid UUID with letters A-F, so lower-casing it always gives an
    /// invalid name (a random UUID may be all digits; voice-hub #111).
    static let lettered = "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D"

    static let raceMarker = "SERVICES_HUB_THROWAWAY_RACE_CHILD"

    static func main() {
        if let child = ProcessInfo.processInfo.environment[raceMarker] {
            let parts = child.split(separator: "|", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                run("race child") { try raceChild(tag: parts[0], list: parts[1]) }
            } else {
                failures.append("race child: bad marker \(child)")
            }
            finish("ThrowawayDefaultsTests race child")
        }
        // `--race-only`: just the child-process check (the Mac RED control).
        if CommandLine.arguments.dropFirst().contains("--race-only") {
            run("race", noSuiteFileComesBackAfterRemoveOrAfterTheProcessEnds)
            for base in bases { try? FileManager.default.removeItem(atPath: base) }
            finish("ThrowawayDefaultsTests --race-only")
        }

        run("written and saved", aSuiteThatWasWrittenAndSavedLeavesNoFileBehind)
        run("subclass", aSubclassMadeThroughTheHelperLeavesNoFileBehind)
        run("where", everySuiteNameIsInTheHelpersFolderAndItsFileIsThere)
        run("late write", aWriteAfterRemoveLeavesNoFileBehind)
        run("one of two", removingOneSuiteLeavesAnotherWritable)
        run("foreign", aNameTheHelperDidNotMakeIsNeverRemoved)
        run("platform file", theSuiteFileIsWhereThePlatformKeepsIt)
        run("shape", labelsAndNamesHaveTheHelpersShape)
        run("folder", theFolderIsMadePrivateAndOnlyAPrivateFolderOfOursIsUsed)
        run("prune", pruneRemovesOnlyOldRegularFilesOfTheHelpersShape)
        run("race", noSuiteFileComesBackAfterRemoveOrAfterTheProcessEnds)
        for base in bases { try? FileManager.default.removeItem(atPath: base) }
        expect(ThrowawayDefaults.unremoved.isEmpty, "every suite made in this run was removed: \(ThrowawayDefaults.unremoved.sorted())")
        finish("ThrowawayDefaultsTests")
    }

    static func finish(_ name: String) -> Never {
        guard failures.isEmpty else {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            exit(1)
        }
        print("\(name): PASS (\(checks) checks)")
        exit(0)
    }

    static func assertGone(_ suite: String, _ context: String) {
        let path = ThrowawayDefaults.suiteFile(suite).path
        expect(!FileManager.default.fileExists(atPath: path), "\(context): suite file left behind: \(path)")
        #if !canImport(Darwin)
        // macOS: the helper never asks cfprefsd (that asking is what wrote
        // the file back, Voice Hub #88 round 2), so only the file is checked there.
        expect((UserDefaults.standard.persistentDomain(forName: suite) ?? [:]).isEmpty, "\(context): values left behind")
        #endif
        expect(!ThrowawayDefaults.unremoved.contains(suite), "\(context): still listed as unremoved")
        expect(ThrowawayDefaults.isRemoved(suite), "\(context): not marked removed")
    }

    /// Waits up to `seconds` for `path` to exist (cfprefsd may write late).
    static func waitForFile(_ path: String, seconds: TimeInterval = 20) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !FileManager.default.fileExists(atPath: path) {
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return true
    }

    /// The suite's name without the macOS folder: `<label>.<UUID>`.
    static func name(of suite: String) -> String { (suite as NSString).lastPathComponent }

    static func aSuiteThatWasWrittenAndSavedLeavesNoFileBehind() throws {
        let label = "ServicesHubThrowawayDefaultsTests"
        let (defaults, suite) = ThrowawayDefaults.make(label)
        // The label still says which test made it.
        expect(name(of: suite).hasPrefix(label + "."), "the label leads the name: \(suite)")
        expect(UUID(uuidString: String(name(of: suite).dropFirst(label.count + 1))) != nil, "a UUID follows the label: \(suite)")
        expect(defaults is ThrowawayDefaults.Suite, "make hands out a ThrowawayDefaults.Suite")
        defaults.set("standard", forKey: "visualTheme")
        defaults.set(["scan:port-8080-node"], forKey: "curation.favorites")
        expect(defaults.synchronize(), "synchronize")
        expect(waitForFile(ThrowawayDefaults.suiteFile(suite).path), "the suite is a real file before it is removed")
        expect(ThrowawayDefaults.unremoved.contains(suite), "listed as unremoved before remove")
        expect(!ThrowawayDefaults.isRemoved(suite), "not removed before remove")
        ThrowawayDefaults.remove(suite)
        assertGone(suite, "written and saved")
    }

    static func aSubclassMadeThroughTheHelperLeavesNoFileBehind() throws {
        final class Recording: ThrowawayDefaults.Suite {}
        let (defaults, suite) = ThrowawayDefaults.make("ServicesHubThrowawayDefaultsTests.subclass") { Recording(suiteName: $0) }
        defaults.set(7, forKey: "count")
        expect(defaults.synchronize(), "subclass synchronize")
        ThrowawayDefaults.remove(suite)
        assertGone(suite, "subclass")
    }

    /// On macOS every suite the helper hands out (make, make with a subclass,
    /// newSuite + open) is named by an absolute path in the helper's one
    /// folder, and its file appears there, at `<name>.plist`, after a
    /// synchronized write. On Linux the name is `<label>.<UUID>` and the file
    /// is in the XDG config folder.
    static func everySuiteNameIsInTheHelpersFolderAndItsFileIsThere() throws {
        final class Recording: ThrowawayDefaults.Suite {}
        let plain = ThrowawayDefaults.make("ServicesHubThrowawayDefaultsTests.where")
        let subclass = ThrowawayDefaults.make("ServicesHubThrowawayDefaultsTests.where-subclass") { Recording(suiteName: $0) }
        let named = ThrowawayDefaults.newSuite("ServicesHubThrowawayDefaultsTests.where-opened")
        let opened = ThrowawayDefaults.open(named)
        let all: [(UserDefaults, String, String)] = [
            (plain.defaults, plain.suite, "ServicesHubThrowawayDefaultsTests.where"),
            (subclass.defaults, subclass.suite, "ServicesHubThrowawayDefaultsTests.where-subclass"),
            (opened, named, "ServicesHubThrowawayDefaultsTests.where-opened"),
        ]
        defer { all.forEach { ThrowawayDefaults.remove($0.1) } }
        #if canImport(Darwin)
        guard let resolved = realpath(FileManager.default.temporaryDirectory.path, nil) else {
            throw Failed(description: "the temporary folder has no real path")
        }
        let folder = String(cString: resolved) + "/ServicesHub-ThrowawayDefaults"
        free(resolved)
        expect(ThrowawayDefaults.folder == folder, "the helper's folder is \(folder), not \(ThrowawayDefaults.folder)")
        let attributes = try FileManager.default.attributesOfItem(atPath: folder)
        expect(attributes[.type] as? FileAttributeType == .typeDirectory, "the helper's folder is a folder")
        expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700, "the helper's folder is 0700")
        #else
        let folder = ThrowawayDefaults.suiteFile("x").deletingLastPathComponent().path
        #endif
        for (defaults, suite, label) in all {
            #if canImport(Darwin)
            expect(suite.hasPrefix("/"), "not an absolute path: \(suite)")
            expect((suite as NSString).deletingLastPathComponent == folder, "not in the helper's folder: \(suite)")
            expect(ThrowawayDefaults.isInFolder(suite), "isInFolder: \(suite)")
            expect(ThrowawayDefaults.suiteFile(suite).path == suite + ".plist", "suiteFile is <name>.plist: \(suite)")
            #else
            expect(!suite.contains("/"), "a plain name on Linux: \(suite)")
            expect(ThrowawayDefaults.suiteFile(suite).path == folder + "/" + suite + ".plist", "suiteFile on Linux: \(suite)")
            #endif
            expect(name(of: suite).hasPrefix(label + "."), "the label leads the name: \(suite)")
            expect(ThrowawayDefaults.isName(name(of: suite)), "isName: \(suite)")
            defaults.set("here", forKey: "value")
            expect(defaults.synchronize(), "synchronize: \(suite)")
            expect(ThrowawayDefaults.open(suite).string(forKey: "value") == "here", "a reopened suite reads the value: \(suite)")
            let file = ThrowawayDefaults.suiteFile(suite).path
            expect(waitForFile(file), "no file at \(file) after a synchronized write")
            expect((file as NSString).deletingLastPathComponent == folder, "the file is in \(folder): \(file)")
        }
    }

    /// A write after `remove` (an observer, a late background save) would
    /// make the platform write the file again. Every preferences object the
    /// helper made drops it, whatever setter it uses.
    static func aWriteAfterRemoveLeavesNoFileBehind() throws {
        let writes: [(String, (UserDefaults, String) -> Void)] = [
            ("object", { defaults, _ in defaults.set("after", forKey: "value") }),
            ("Int", { defaults, _ in defaults.set(1, forKey: "int") }),
            ("Float", { defaults, _ in defaults.set(Float(1), forKey: "float") }),
            ("Double", { defaults, _ in defaults.set(1.5, forKey: "double") }),
            ("Bool", { defaults, _ in defaults.set(true, forKey: "bool") }),
            ("URL", { defaults, _ in defaults.set(URL(fileURLWithPath: "/"), forKey: "url") }),
            ("removeObject", { defaults, _ in defaults.removeObject(forKey: "value") }),
            ("setPersistentDomain", { defaults, suite in defaults.setPersistentDomain(["value": "after"], forName: suite) }),
            ("removePersistentDomain", { defaults, suite in defaults.removePersistentDomain(forName: suite) }),
        ]
        // Each kind of write on its own suite, through the first object and
        // through a second one over the same suite (a relaunch).
        for (kind, write) in writes {
            for reopen in [false, true] {
                let (made, suite) = ThrowawayDefaults.make("ServicesHubThrowawayDefaultsTests.late")
                let defaults = reopen ? ThrowawayDefaults.open(suite) : made
                defaults.set("before", forKey: "value")
                expect(defaults.synchronize(), "\(kind): synchronize before remove")
                ThrowawayDefaults.remove(suite)
                write(defaults, suite)
                #if !canImport(Darwin)
                // swift-corelibs writes the file only here; macOS writes it by itself.
                _ = defaults.synchronize()
                #endif
                expect(!FileManager.default.fileExists(atPath: ThrowawayDefaults.suiteFile(suite).path),
                       "\(kind) after remove (reopened: \(reopen)) wrote the file again")
                assertGone(suite, "\(kind) after remove (reopened: \(reopen))")
            }
        }
    }

    /// A late write to one suite never stops writes to another, live one.
    static func removingOneSuiteLeavesAnotherWritable() throws {
        let (gone, goneSuite) = ThrowawayDefaults.make("ServicesHubThrowawayDefaultsTests.gone")
        let (live, liveSuite) = ThrowawayDefaults.make("ServicesHubThrowawayDefaultsTests.live")
        defer { ThrowawayDefaults.remove(liveSuite) }
        ThrowawayDefaults.remove(goneSuite)
        gone.set("after", forKey: "value")
        live.set("live", forKey: "value")
        expect(live.string(forKey: "value") == "live", "the live suite still takes writes")
        expect(!ThrowawayDefaults.isRemoved(liveSuite), "the live suite is not removed")
        assertGone(goneSuite, "one of two")
    }

    /// Never a file the helper did not make: another suite of the same shape
    /// (another run's leftover, a real preferences file) stays.
    static func aNameTheHelperDidNotMakeIsNeverRemoved() throws {
        let (defaults, suite) = ThrowawayDefaults.make("ServicesHubThrowawayDefaultsTests.kept")
        defaults.set("kept", forKey: "value")
        expect(defaults.synchronize(), "kept: synchronize")
        // The same shape in the same place, another UUID: not this helper's,
        // so nothing happens.
        let foreign = String(suite.dropLast(36)) + UUID().uuidString
        expect(foreign != suite, "the foreign name differs")
        expect(!ThrowawayDefaults.unremoved.contains(foreign), "the foreign name is not the helper's")
        // Its file is there (another run's leftover, written by hand here,
        // never through the preferences system) and must stay.
        let foreignFile = ThrowawayDefaults.suiteFile(foreign).path
        expect(FileManager.default.createFile(atPath: foreignFile, contents: Data("leftover".utf8)), "the foreign file")
        defer { try? FileManager.default.removeItem(atPath: foreignFile) }
        ThrowawayDefaults.remove(foreign)
        expect(FileManager.default.fileExists(atPath: foreignFile), "a file of a name the helper did not make stays")
        ThrowawayDefaults.remove("")
        ThrowawayDefaults.remove("../\(suite)")
        #if canImport(Darwin)
        // The same name without the folder (a plain-named suite in
        // ~/Library/Preferences) is not this helper's either.
        ThrowawayDefaults.remove(name(of: suite))
        #endif
        expect(!ThrowawayDefaults.isRemoved(foreign), "a name it did not make is not its to retire")
        expect(defaults.string(forKey: "value") == "kept", "the helper's own suite keeps its value")
        expect(defaults.persistentDomain(forName: suite)?["value"] as? String == "kept", "the saved domain is kept")
        expect(waitForFile(ThrowawayDefaults.suiteFile(suite).path), "the helper's own file is kept")
        expect(ThrowawayDefaults.unremoved.contains(suite), "the helper's own suite is still unremoved")
        // Removing its own suite twice is harmless.
        ThrowawayDefaults.remove(suite)
        ThrowawayDefaults.remove(suite)
        assertGone(suite, "kept, then removed twice")
    }

    /// The file `remove` deletes is the platform's own place for the suite.
    static func theSuiteFileIsWhereThePlatformKeepsIt() throws {
        let suite = ThrowawayDefaults.newSuite("ServicesHub.Example")
        defer { ThrowawayDefaults.remove(suite) }
        let path = ThrowawayDefaults.suiteFile(suite).path
        #if canImport(Darwin)
        // cfprefsd keeps a suite named by an absolute path at `<name>.plist`.
        expect(path == suite + ".plist", "suiteFile is <name>.plist: \(path)")
        expect(!path.contains("/Library/Preferences/"), "never in Library/Preferences: \(path)")
        #else
        expect(path.hasSuffix("/\(suite).plist"), "suiteFile on Linux: \(path)")
        #endif
    }

    static func labelsAndNamesHaveTheHelpersShape() throws {
        for label in ["ServicesHubThemeSettingsTests", "ServicesHubCurationTests.endpoint", "ServicesHubCurationTests.ipv6",
                      "ServicesHubCurationTests", "services-hub.x", "a_b"] {
            expect(ThrowawayDefaults.isLabel(label), "a label: \(label)")
            expect(ThrowawayDefaults.isName("\(label).\(UUID().uuidString)"), "a name: \(label)")
        }
        for label in ["", ".hidden", "a/b", "../x", "a b", "é", String(repeating: "a", count: 129)] {
            expect(!ThrowawayDefaults.isLabel(label), "not a label: \(label)")
        }
        // The lower-case fixture must really differ from the canonical form.
        expect(lettered.lowercased() != lettered && UUID(uuidString: lettered)?.uuidString == lettered,
               "the lettered fixture is a canonical UUID with letters")
        expect(ThrowawayDefaults.isName("ServicesHub.X.\(lettered)"), "the lettered fixture is a valid name")
        for name in ["ServicesHub.X", "ServicesHub.X.\(lettered.lowercased())", "ServicesHub.X-\(lettered)", ".\(lettered)", lettered,
                     "a/b.\(lettered)", "ServicesHub.X.\(lettered).plist", "ServicesHub.X.\(lettered)x"] {
            expect(!ThrowawayDefaults.isName(name), "not a name: \(name)")
        }
    }

    // MARK: The helper's folder (the macOS home of every suite)

    static func freshBase() throws -> String {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("sh42-base-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: false)
        bases.append(base)
        return base
    }

    static func refused(_ base: String) -> Bool {
        do { _ = try ThrowawayDefaults.ownFolder(in: base); return false } catch { return true }
    }

    static func theFolderIsMadePrivateAndOnlyAPrivateFolderOfOursIsUsed() throws {
        let base = try freshBase()
        let folder = try ThrowawayDefaults.ownFolder(in: base)
        expect((folder as NSString).lastPathComponent == "ServicesHub-ThrowawayDefaults", "the folder's name: \(folder)")
        let attributes = try FileManager.default.attributesOfItem(atPath: folder)
        expect(attributes[.type] as? FileAttributeType == .typeDirectory, "the folder is a folder")
        expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700, "the folder is made 0700")
        let again = try ThrowawayDefaults.ownFolder(in: base)
        expect(again == folder, "the same folder on the next use")

        // Opened to others: refused, not repaired.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        expect(refused(base), "a folder open to others is refused")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)

        // A link there (even to a private folder of ours) and a file are refused.
        for kind in ["link", "file"] {
            let other = try freshBase()
            let target = (other as NSString).appendingPathComponent("target")
            try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let place = (other as NSString).appendingPathComponent("ServicesHub-ThrowawayDefaults")
            if kind == "link" {
                try FileManager.default.createSymbolicLink(atPath: place, withDestinationPath: target)
            } else {
                expect(FileManager.default.createFile(atPath: place, contents: Data()), "a file in the folder's place")
            }
            expect(refused(other), "a \(kind) in the folder's place is refused")
        }
        expect(refused(FileManager.default.temporaryDirectory.appendingPathComponent("sh42-missing-\(UUID().uuidString)").path),
               "a missing base is refused")
    }

    static func pruneRemovesOnlyOldRegularFilesOfTheHelpersShape() throws {
        let folder = try ThrowawayDefaults.ownFolder(in: try freshBase())
        let manager = FileManager.default
        let old = Date().addingTimeInterval(-2 * 60 * 60)
        func path(_ name: String) -> String { (folder as NSString).appendingPathComponent(name) }
        func file(_ name: String, at date: Date) throws {
            expect(manager.createFile(atPath: path(name), contents: Data("x".utf8)), "fixture \(name)")
            try manager.setAttributes([.modificationDate: date], ofItemAtPath: path(name))
        }
        let uuid = { UUID().uuidString }
        let stale = "ServicesHubThemeSettingsTests.\(uuid()).plist"
        try file(stale, at: old)
        let young = "ServicesHubThemeSettingsTests.\(uuid()).plist"
        try file(young, at: Date())
        // Old, but not this helper's shape (the lower-case one uses a UUID
        // with letters, so it is never canonical).
        let others = ["notes.plist", "ServicesHubThemeSettingsTests.plist", "ServicesHubThemeSettingsTests.\(uuid()).plist.lock",
                      "ServicesHubThemeSettingsTests.\(lettered.lowercased()).plist", "ServicesHubThemeSettingsTests.\(uuid())"]
        for name in others { try file(name, at: old) }
        // Old and of the helper's shape, but a link (its old target stays) and a folder.
        let outside = (try freshBase() as NSString).appendingPathComponent("target.plist")
        expect(manager.createFile(atPath: outside, contents: Data("t".utf8)), "the link's target")
        try manager.setAttributes([.modificationDate: old], ofItemAtPath: outside)
        let link = "ServicesHubThemeSettingsTests.\(uuid()).plist"
        try manager.createSymbolicLink(atPath: path(link), withDestinationPath: outside)
        let directory = "ServicesHubThemeSettingsTests.\(uuid()).plist"
        try manager.createDirectory(atPath: path(directory), withIntermediateDirectories: false)
        try file("\(directory)/ServicesHubThemeSettingsTests.\(uuid()).plist", at: old)
        try manager.setAttributes([.modificationDate: old], ofItemAtPath: path(directory))

        let pruned = ThrowawayDefaults.prune(folder, now: Date())
        expect(pruned == [stale], "prune removes only the stale file: \(pruned)")
        expect(!manager.fileExists(atPath: path(stale)), "the stale file is gone")
        for name in [young, link, directory] + others {
            let kept = (try? manager.attributesOfItem(atPath: path(name))) != nil
            expect(kept, "\(name) was removed")
        }
        expect(manager.fileExists(atPath: outside), "a link's target is never touched")
        let below = (try? manager.contentsOfDirectory(atPath: path(directory)))?.count
        expect(below == 1, "nothing below the folder")
        expect(ThrowawayDefaults.prune(folder, now: Date()) == [], "a second prune finds nothing")
        expect(ThrowawayDefaults.prune(path("missing"), now: Date()) == [], "a missing folder prunes nothing")
    }

    // MARK: Nothing comes back after the process ends

    /// The real user's home from the user database: on macOS
    /// `NSHomeDirectory()` follows `CFFIXED_USER_HOME`, cfprefsd does not.
    static func realHome() throws -> String {
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16_384)
        let home: String? = buffer.withUnsafeMutableBufferPointer { bytes in
            guard let base = bytes.baseAddress, getpwuid_r(getuid(), &entry, base, bytes.count, &result) == 0, result != nil,
                  let directory = entry.pw_dir else { return nil }
            return String(cString: directory)
        }
        guard let home, home.hasPrefix("/") else { throw Failed(description: "no home folder for this user") }
        return home
    }

    /// Where the platform would put a suite with a plain name: the real
    /// `~/Library/Preferences` on macOS, the XDG config folder on Linux.
    static func platformPreferencesFolder() throws -> String {
        #if canImport(Darwin)
        return try realHome() + "/Library/Preferences"
        #else
        return ThrowawayDefaults.suiteFile("x").deletingLastPathComponent().path
        #endif
    }

    /// The measured macOS race (Voice Hub #88): a suite file deleted from
    /// `~/Library/Preferences` came back up to ~15 s after `synchronize()`,
    /// often after the process ended. A child process (this test binary
    /// again) makes 16 suites under a run tag of its own, writes and
    /// synchronizes each, removes them all through the helper (4 get one more
    /// write after their remove) and exits. For 20 s after it ended, the
    /// parent watches the platform's preferences folder (on macOS the real
    /// `~/Library/Preferences`, home from the user database) for any file
    /// with that run tag: there must be none. A failing run deletes exactly
    /// the regular files it reported.
    static func noSuiteFileComesBackAfterRemoveOrAfterTheProcessEnds() throws {
        let preferences = try platformPreferencesFolder()
        let tag = "run" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let folder = try freshBase()
        let list = (folder as NSString).appendingPathComponent("suites.txt")
        guard let executable = Bundle.main.executableURL else { throw Failed(description: "no path to this test binary") }
        let child = Process()
        child.executableURL = executable
        child.arguments = []
        var environment = ProcessInfo.processInfo.environment
        environment[raceMarker] = "\(tag)|\(list)"
        child.environment = environment
        try child.run()
        let deadline = Date().addingTimeInterval(60)
        while child.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if child.isRunning {
            kill(child.processIdentifier, SIGKILL)
            child.waitUntilExit()
            failures.append("the race child did not finish in 60 s")
        }
        expect(child.terminationStatus == 0, "the race child failed (see its output)")
        // Watch for 20 s after the child ended (cfprefsd's delay was up to ~15 s).
        var seen = Set<String>()
        let watchEnd = Date().addingTimeInterval(20)
        repeat {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: preferences)) ?? []
            seen.formUnion(names.filter { $0.contains(tag) })
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < watchEnd
        seen.formUnion(((try? FileManager.default.contentsOfDirectory(atPath: preferences)) ?? []).filter { $0.contains(tag) })
        let suites = ((try? String(contentsOfFile: list, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        expect(suites.count == 16, "the child named every suite it made (\(suites.count))")
        expect(suites.allSatisfy { $0.contains(tag) }, "every suite the child named carries the run tag")
        expect(seen.isEmpty, "suite files in \(preferences) within 20 s after the child's remove and exit: \(seen.sorted())")
        // A failing run leaves nothing either: only the regular files it
        // reported (names with this run's tag), in that one folder.
        for name in seen {
            let path = (preferences as NSString).appendingPathComponent(name)
            if (try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeRegular {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
    }

    static func raceChild(tag: String, list: String) throws {
        var race: [(UserDefaults, String)] = []
        var late: [(UserDefaults, String)] = []
        for index in 0..<16 {
            let made = ThrowawayDefaults.make(index < 12 ? "ServicesHubThrowawayDefaultsTests.race-\(tag)"
                                                         : "ServicesHubThrowawayDefaultsTests.race-late-\(tag)")
            made.defaults.set("value \(index)", forKey: "value")
            expect(made.defaults.synchronize(), "race child: synchronize \(index)")
            if index < 12 { race.append(made) } else { late.append(made) }
        }
        let suites = (race + late).map(\.1)
        // Named before anything is removed, so the parent knows every one.
        try suites.joined(separator: "\n").write(toFile: list, atomically: true, encoding: .utf8)
        suites.forEach(ThrowawayDefaults.remove)
        for (defaults, _) in late {
            defaults.set("after", forKey: "value")
            #if !canImport(Darwin)
            _ = defaults.synchronize()
            #endif
        }
    }
}
