import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// #31: the ~/.local/bin/services-hub link, against a temporary HOME only.
// Fake app bundles with a stand-in helper; never the real home or app.
@main
struct CLILinkTests {
    static var failures: [String] = []
    static var checks = 0
    static func expect(_ ok: Bool, _ message: String) {
        checks += 1
        if !ok { failures.append(message) }
    }

    static let fm = FileManager.default

    /// `<root>/<name>/Contents/Helpers/services-hub` (executable) plus an
    /// Info.plist with `identifier` (nil: no plist).
    @discardableResult
    static func makeApp(_ root: String, _ name: String, identifier: String?) throws -> String {
        let app = (root as NSString).appendingPathComponent(name)
        let helpers = (app as NSString).appendingPathComponent("Contents/Helpers")
        try fm.createDirectory(atPath: helpers, withIntermediateDirectories: true)
        let helper = (helpers as NSString).appendingPathComponent("services-hub")
        try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: helper))
        chmod(helper, 0o755)
        if let identifier {
            let plist: [String: Any] = ["CFBundleIdentifier": identifier]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: URL(fileURLWithPath: (app as NSString).appendingPathComponent("Contents/Info.plist")))
        }
        return helper
    }

    static func target(_ path: String) -> String? { try? fm.destinationOfSymbolicLink(atPath: path) }
    static func isLink(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }
    static func mode(_ path: String) -> mode_t {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode & 0o777 : 0
    }
    static func binEntries(_ home: String) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: home + "/.local/bin")) ?? []).sorted()
    }

    static func main() throws {
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("shcli.\(getpid()).\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(atPath: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: base) }
        let apps = base + "/Applications"
        let ours = try makeApp(apps, "Services Hub.app", identifier: CLILink.bundleIdentifier)
        let otherCopy = try makeApp(apps + "/old", "Services Hub.app", identifier: CLILink.bundleIdentifier)
        let renamedOurs = try makeApp(apps, "Hub Renamed.app", identifier: CLILink.bundleIdentifier)
        let foreignApp = try makeApp(apps, "Other.app", identifier: "org.example.other")
        let namedLikeUs = try makeApp(apps + "/fake", "Services Hub.app", identifier: "org.example.impostor")
        let unreadable = try makeApp(apps + "/broken", "Services Hub.app", identifier: nil)
        try Data("not a plist".utf8).write(to: URL(fileURLWithPath: apps + "/broken/Services Hub.app/Contents/Info.plist"))
        var homes = 0
        func freshHome() throws -> (home: String, link: CLILink) {
            homes += 1
            let home = base + "/home\(homes)"
            try fm.createDirectory(atPath: home, withIntermediateDirectories: false)
            return (home, CLILink(home: home, helperPath: ours))
        }

        // Free path: launch creates ~/.local/bin and links this copy.
        do {
            let (home, link) = try freshHome()
            expect(link.linkPath == home + "/.local/bin/services-hub", "link path is ~/.local/bin/services-hub")
            expect(link.state() == .missing && !fm.fileExists(atPath: home + "/.local/bin"), "free: nothing there yet")
            expect(link.ensureAtLaunch() == .linked, "free: launch links")
            expect(target(link.linkPath) == ours && link.state() == .installed, "free: links to this copy's helper")
            expect(mode(home + "/.local/bin") == 0o755, "free: ~/.local/bin created 0755")
            expect(link.ensureAtLaunch() == .alreadyLinked, "ours: a second launch changes nothing")
            expect(binEntries(home) == ["services-hub"], "free: no temporary file left")
            expect(!link.removedByUser, "free: nothing remembered")
        }

        // Ours, moved or deleted: a broken link into a Services Hub app is repaired.
        do {
            let (home, link) = try freshHome()
            try fm.createDirectory(atPath: home + "/.local/bin", withIntermediateDirectories: true)
            for gone in [apps + "/gone/Services Hub.app/Contents/Helpers/services-hub", apps + "/gone/Services Hub 2.app/Contents/Helpers/services-hub",
                         apps + "/gone/ServicesHub copy.app/Contents/Helpers/services-hub"] {
                try? fm.removeItem(atPath: link.linkPath)
                try fm.createSymbolicLink(atPath: link.linkPath, withDestinationPath: gone)
                expect(link.state() == .otherCopy(target: gone), "dangling \(gone) is ours by name")
                expect(link.ensureAtLaunch() == .linked && target(link.linkPath) == ours, "launch repairs a broken link of ours (\(gone))")
            }
            expect(binEntries(home) == ["services-hub"], "repair: no temporary file left")
        }

        // Another working copy: launch leaves it alone; install takes it over; remove removes it.
        do {
            let (_, link) = try freshHome()
            try fm.createDirectory(atPath: (link.linkPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: link.linkPath, withDestinationPath: otherCopy)
            expect(link.state() == .otherCopy(target: otherCopy), "working other copy is ours")
            expect(link.ensureAtLaunch() == .leftAlone(.otherCopy(target: otherCopy)) && target(link.linkPath) == otherCopy,
                   "launch never takes a working link from another copy")
            expect((try? link.install()) == .installed && target(link.linkPath) == ours, "install points it at this copy")
            try fm.removeItem(atPath: link.linkPath)
            try fm.createSymbolicLink(atPath: link.linkPath, withDestinationPath: renamedOurs)
            expect(link.state() == .otherCopy(target: renamedOurs), "a renamed bundle with our identifier is ours")
        }

        // Foreign file, folder and links: never overwritten, followed or removed.
        let foreignTargets = [("plain", "/usr/bin/env"), ("other app", foreignApp), ("dangling other app", apps + "/gone/Unrelated.app/Contents/Helpers/services-hub"),
                              ("impostor named like us", namedLikeUs), ("unreadable plist", unreadable), ("relative", "../tool")]
        for (label, destination) in foreignTargets {
            let (home, link) = try freshHome()
            try fm.createDirectory(atPath: home + "/.local/bin", withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: link.linkPath, withDestinationPath: destination)
            expect(link.state() == .foreignLink(target: destination), "foreign link (\(label)) is someone else's")
            expect(link.ensureAtLaunch() == .leftAlone(.foreignLink(target: destination)), "launch leaves a foreign link (\(label)) alone")
            var installRefused = false, removeRefused = false
            do { try link.install() } catch let failure as CLILink.Failure { installRefused = failure.kind == .foreign }
            do { try link.remove() } catch let failure as CLILink.Failure { removeRefused = failure.kind == .foreign }
            expect(installRefused && removeRefused, "install and remove refuse a foreign link (\(label))")
            expect(target(link.linkPath) == destination && binEntries(home) == ["services-hub"], "foreign link (\(label)) unchanged, no temp left")
            expect(!link.removedByUser, "refused remove remembers nothing (\(label))")
        }
        do {
            let (home, link) = try freshHome()
            try fm.createDirectory(atPath: home + "/.local/bin", withIntermediateDirectories: true)
            try Data("#!/bin/sh\necho mine\n".utf8).write(to: URL(fileURLWithPath: link.linkPath))
            expect(link.state() == .foreignFile && link.ensureAtLaunch() == .leftAlone(.foreignFile), "a foreign file is left alone at launch")
            var refused = 0
            do { try link.install() } catch let failure as CLILink.Failure { if failure.kind == .foreign { refused += 1 } }
            do { try link.remove() } catch let failure as CLILink.Failure { if failure.kind == .foreign { refused += 1 } }
            expect(refused == 2 && (try? String(contentsOfFile: link.linkPath, encoding: .utf8)) == "#!/bin/sh\necho mine\n",
                   "a foreign file is never overwritten or removed")
            try fm.removeItem(atPath: link.linkPath)
            try fm.createDirectory(atPath: link.linkPath, withIntermediateDirectories: false)
            expect(link.state() == .foreignFile && link.ensureAtLaunch() == .leftAlone(.foreignFile), "a folder at the path is left alone")
        }
        do {
            // ~/.local/bin itself is a file: launch fails quietly, never throws.
            let (home, link) = try freshHome()
            try fm.createDirectory(atPath: home + "/.local", withIntermediateDirectories: true)
            try Data().write(to: URL(fileURLWithPath: home + "/.local/bin"))
            if case .failed = link.ensureAtLaunch() { expect(true, "") } else { expect(false, "a non-folder ~/.local/bin is a quiet launch failure") }
        }

        // Removal is remembered: launches keep it removed until install.
        do {
            let (home, link) = try freshHome()
            link.ensureAtLaunch()
            expect((try? link.remove()) == .missing && !isLink(link.linkPath), "remove deletes our link")
            let marker = home + "/.config/services-hub/cli-link-removed"
            expect(link.removedByUser && fm.fileExists(atPath: marker), "removal is remembered next to the manifests")
            expect(mode(marker) == 0o600 && mode(home + "/.config/services-hub") == 0o700, "memory is owner-only (0600 file, 0700 folder)")
            expect(link.ensureAtLaunch() == .keptRemoved && link.state() == .missing, "launch keeps a removed link removed")
            let again = CLILink(home: home, helperPath: ours)
            expect(again.removedByUser && again.ensureAtLaunch() == .keptRemoved, "a new instance (next launch, or the CLI) reads the same memory")
            expect((try? link.remove()) == .missing, "removing again is fine")
            expect((try? link.install()) == .installed && !link.removedByUser && !fm.fileExists(atPath: marker), "install (Reinstall) forgets the removal")
            expect(link.ensureAtLaunch() == .alreadyLinked, "after reinstall launches keep it")
            // A symlink at the marker path is not followed or replaced.
            try link.remove()
            try fm.removeItem(atPath: marker)
            try fm.createSymbolicLink(atPath: marker, withDestinationPath: base + "/elsewhere")
            expect(!link.removedByUser, "a link at the marker path is not a memory")
            var refused = false
            do { try link.memory.setRemoved(true) } catch { refused = true }
            expect(refused && !fm.fileExists(atPath: base + "/elsewhere"), "the memory never writes through a link")
        }

        // A copy without a bundled helper (standalone CLI / dev build).
        do {
            let (home, _) = try freshHome()
            let none = CLILink(home: home, helperPath: nil)
            expect(none.ensureAtLaunch() == .noHelper && !fm.fileExists(atPath: home + "/.local"), "no helper: launch creates nothing")
            var kind: CLILink.Failure.Kind?
            do { try none.install() } catch let failure as CLILink.Failure { kind = failure.kind }
            expect(kind == .noHelper && !fm.fileExists(atPath: home + "/.local"), "no helper: install refuses and creates nothing")
            let missingHelper = CLILink(home: home, helperPath: apps + "/nowhere/Services Hub.app/Contents/Helpers/services-hub")
            expect(missingHelper.ensureAtLaunch() == .noHelper, "a helper that is not there is no helper")
            // A standalone copy still reports and removes a link of ours.
            let real = CLILink(home: home, helperPath: ours)
            real.ensureAtLaunch()
            expect(none.state() == .otherCopy(target: ours), "standalone sees the app's link as a Services Hub link")
            expect((try? none.remove()) == .missing && none.removedByUser, "standalone remove works and is remembered")
            try real.install()
        }

        // Which executable is a bundled helper.
        expect(CLILink.bundledHelper(executable: ours) == ours, "the helper inside Services Hub.app is bundled")
        expect(CLILink.bundledHelper(executable: renamedOurs) == renamedOurs, "a renamed bundle with our identifier is bundled")
        expect(CLILink.bundledHelper(executable: foreignApp) == nil && CLILink.bundledHelper(executable: namedLikeUs) == nil,
               "another app's helper is not ours")
        expect(CLILink.bundledHelper(executable: "/usr/local/bin/services-hub") == nil, "a standalone build is not bundled")
        expect(CLILink.isServicesHubName("Services Hub.app") && CLILink.isServicesHubName("ServicesHub.app")
               && CLILink.isServicesHubName("Services Hub 2.app") && CLILink.isServicesHubName("Services Hub copy.app")
               && CLILink.isServicesHubName("Services Hub (1).app"), "our names and Finder copies")
        expect(!CLILink.isServicesHubName("Services.app") && !CLILink.isServicesHubName("Services Hub Pro.app")
               && !CLILink.isServicesHubName("Unrelated.app") && !CLILink.isServicesHubName("Services Hub"), "other names are not ours")

        // PATH status and the login-shell probe's marker.
        expect(CLILink.isOnPath("/u/.local/bin", path: "/usr/bin:/u/.local/bin/:/bin"), "on PATH (trailing slash)")
        expect(!CLILink.isOnPath("/u/.local/bin", path: "/usr/bin:/bin") && !CLILink.isOnPath("/u/.local/bin", path: nil), "not on PATH")
        expect(CLILink.parseProbe("motd\n\(CLILink.pathMarker)/a:/b\n") == "/a:/b", "probe output parsed after the marker")
        expect(CLILink.parseProbe("noise only\n") == nil, "no marker, no PATH")

        // The report the CLI and Settings show.
        do {
            let (_, link) = try freshHome()
            link.ensureAtLaunch()
            let report = link.report(state: link.state(), onPath: false)
            expect(report["state"] == .string("installed") && report["link"] == .string(link.linkPath) && report["onPath"] == .bool(false)
                   && report["removedByUser"] == .bool(false) && report["helper"] == .string(ours), "report fields")
        }

        // (scripts/tests/test_control_wiring.py checks bundleIdentifier against the project.)

        if failures.isEmpty {
            print("CLILinkTests: PASS (\(checks) checks)")
        } else {
            failures.forEach { print("FAIL: \($0)") }
            exit(1)
        }
    }
}
