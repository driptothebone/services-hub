import Combine
import Foundation
import Security
import ServiceManagement

// No live login-item registration/query in this harness. All other state/form/
// manifest code is the exact app source; process actions are injected recorders.
enum LoginItem {
    static let isEnabled = false
    static let needsApproval = false
    static func setEnabled(_ enabled: Bool) -> SMAppService.Status { .notRegistered }
}

private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    private let mutex = NSLock()
    override func object(forKey key: String) -> Any? {
        mutex.lock(); defer { mutex.unlock() }; return values[key]
    }
    override func bool(forKey key: String) -> Bool { object(forKey: key) as? Bool ?? false }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func set(_ value: Any?, forKey key: String) {
        mutex.lock(); defer { mutex.unlock() }; values[key] = value
    }
    override func register(defaults registration: [String: Any]) {
        mutex.lock(); defer { mutex.unlock() }
        for (key, value) in registration where values[key] == nil { values[key] = value }
    }
}

/// A status probe whose answer for one item the test sets; counts that
/// item's probes (any thread). Rows left by earlier tests read as stopped.
private final class ScriptedProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let id: String
    private var current: Services.Observation
    private var count = 0
    init(id: String, _ first: Services.Observation) { self.id = id; current = first }
    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
    func reply(_ next: Services.Observation) { lock.lock(); current = next; lock.unlock() }
    func observe(_ manifest: ServiceManifest, _ processes: ProcessSnapshotRound) -> Services.Observation {
        lock.lock(); defer { lock.unlock() }
        guard manifest.id == id else { return Services.Observation(running: false, portInUseByOther: false) }
        count += 1
        return current
    }
}

/// #28: repeating timers on a fake clock; counts what the app schedules.
private final class StepTimers: RefreshTimerScheduling {
    final class Handle: RefreshTimerHandle {
        let interval: TimeInterval
        var next: TimeInterval
        let fire: () -> Void
        var cancelled = false
        init(_ interval: TimeInterval, _ next: TimeInterval, _ fire: @escaping () -> Void) { self.interval = interval; self.next = next; self.fire = fire }
        func cancel() { cancelled = true }
    }
    var now: TimeInterval = 0
    var handles: [Handle] = []
    var active: [Handle] { handles.filter { !$0.cancelled } }
    func schedule(every interval: TimeInterval, tolerance: TimeInterval, _ fire: @escaping () -> Void) -> RefreshTimerHandle {
        let handle = Handle(interval, now + interval, fire)
        handles.append(handle)
        return handle
    }
    func advance(by seconds: TimeInterval) {
        let end = now + seconds
        while let due = active.filter({ $0.next <= end }).min(by: { $0.next < $1.next }) {
            now = due.next
            due.next += due.interval
            due.fire()
        }
        now = end
    }
}

/// A scan's helpers, answered from fixtures and counted (any thread). The
/// first helper call is slowed down so a test can see the cached results
/// still on screen while the scan runs.
private final class CountingRunner: DiscoveryCommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
    func run(executable: String, arguments: [String], timeout: TimeInterval, maximumOutputBytes: Int) -> DiscoveryToolOutput {
        lock.lock(); count += 1; let first = count == 1; lock.unlock()
        if first { usleep(200_000) }
        if executable == "/usr/sbin/lsof" {
            return DiscoveryToolOutput(stdout: arguments.contains("-iTCP") ? "p501\ncpython3.12\nf3\nPTCP\nn*:8080\n" : "", succeeded: true)
        }
        return DiscoveryToolOutput(stdout: "PID\tStatus\tLabel\n-\t0\torg.example.backup\n", succeeded: true)
    }
}

/// A status probe for every item: counts probes per manifest id (any thread)
/// and reads everything as running, so nothing is respawned while open.
private final class CountingProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    func calls(_ id: String) -> Int { lock.lock(); defer { lock.unlock() }; return counts[id] ?? 0 }
    func observe(_ manifest: ServiceManifest, _ processes: ProcessSnapshotRound) -> Services.Observation {
        lock.lock(); counts[manifest.id, default: 0] += 1; lock.unlock()
        return Services.Observation(running: true, portInUseByOther: false, listener: .attributed)
    }
}

/// An in-memory stand-in for the login Keychain (`secret` tests only).
private final class MemoryKeychain: ServiceKeychain {
    var items: [String: Data] = [:]
    var refuse = false
    func account(_ query: [String: Any]) -> String { query[kSecAttrAccount as String] as! String }
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        guard !refuse else { return errSecAuthFailed }
        guard items[account(query)] != nil else { return errSecItemNotFound }
        items[account(query)] = attributes[kSecValueData as String] as? Data
        return errSecSuccess
    }
    func add(_ query: [String: Any]) -> OSStatus {
        guard !refuse else { return errSecAuthFailed }
        if items[account(query)] != nil { return errSecDuplicateItem }
        items[account(query)] = query[kSecValueData as String] as? Data
        return errSecSuccess
    }
    func copy(_ query: [String: Any]) -> (OSStatus, CFTypeRef?) {
        if query[kSecReturnAttributes as String] as? Bool == true {
            return (errSecSuccess, items.keys.map { [kSecAttrAccount as String: $0] } as CFArray)
        }
        guard let data = items[account(query)] else { return (errSecItemNotFound, nil) }
        return (errSecSuccess, data as CFData)
    }
    func delete(_ query: [String: Any]) -> OSStatus {
        items[account(query)] = nil
        return errSecSuccess
    }
}

private struct NoInspector: DiscoveryProcessInspecting {
    func executablePath(_ pid: Int32) -> String? { nil }
    func parentPID(_ pid: Int32) -> Int32? { nil }
}

@main
struct AppStateLifecycleTests {
    static var checks = 0
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }

    @MainActor
    static func testAgentTransport() async throws {
        let cli = CommandLine.arguments[1]
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!).appendingPathComponent("sh-" + String(UUID().uuidString.prefix(6)))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("s").path
        setenv("SERVICES_HUB_CONTROL_SOCKET", path, 1)
        defer { unsetenv("SERVICES_HUB_CONTROL_SOCKET") }
        let queue = DispatchQueue(label: "test.transport-actions")
        var actions: [String] = []
        let state = ServicesAppState(defaults: MemoryDefaults(), serviceQueue: queue,
            startService: { _ in actions.append("start") }, stopService: { _ in actions.append("stop") }, monitorsEnabled: false)
        guard let server = ServicesHubCommandHandler.start(state: state) else { fatalError("fixture socket refused") }
        defer { server.stop() }
        func send(_ args: [String]) async throws -> ControlEnvelope {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async {
                    do {
                        let process = Process()
                        process.executableURL = URL(fileURLWithPath: cli)
                        process.arguments = args
                        process.environment = ProcessInfo.processInfo.environment.merging(["SERVICES_HUB_CONTROL_SOCKET": path]) { _, new in new }
                        let output = Pipe(), errors = Pipe()
                        process.standardOutput = output; process.standardError = errors
                        try process.run()
                        let data = output.fileHandleForReading.readDataToEndOfFile()
                        process.waitUntilExit()
                        let envelope = try JSONDecoder().decode(ControlEnvelope.self, from: data)
                        precondition(process.terminationStatus == (envelope.error?.exit ?? 0))
                        precondition(errors.fileHandleForReading.readDataToEndOfFile().isEmpty)
                        precondition(!String(decoding: data, as: UTF8.self).contains(root.path))
                        continuation.resume(returning: envelope)
                    } catch { continuation.resume(throwing: error) }
                }
            }
        }
        var windowRequests = 0
        state.openMainWindow = { windowRequests += 1 }
        state.showInMenuBarBinding.wrappedValue = false
        let opened = try await send(["open", "--json"])
        expect(opened.ok && windowRequests == 1, "real CLI open routes to the window with both icons off")
        expect(!state.presence.showInDock && !state.presence.showInMenuBar, "open does not change visibility preferences")
        expect(actions.isEmpty, "open never controls a service")
        let id = "org.example.transport"
        let file = root.appendingPathComponent("manifest.json")
        let manifest = ServiceManifest(id: id, name: "Transport fixture", command: "/usr/bin/true", mode: .supervised,
            healthcheck: HealthCheck(type: .pidfile))
        try JSONEncoder().encode(manifest).write(to: file)
        let added = try await send(["add", file.path]); expect(added.ok, "real CLI imports through same-UID app handler")
        let refused = try await send(["control", id, "on", "--yes"]); expect(!refused.ok, "socket cannot bypass human trust")
        let row = state.managed.first { $0.id == id }!
        state.trustManaged(row.generation)
        let opted = try await send(["control", id, "on", "--yes"]); expect(opted.ok, "real CLI opts trusted row into control")
        let started = try await send(["start", id]); expect(started.ok, "real CLI start accepted")
        queue.sync {}; expect(actions == ["start"], "real transport invokes injected start once")
        let stopped = try await send(["stop", id]); expect(stopped.ok, "real CLI stop accepted")
        queue.sync {}; expect(actions == ["start", "stop"], "real transport invokes injected stop once")
        let off = try await send(["control", id, "off"]); expect(off.ok, "real CLI revokes permission")
        let denied = try await send(["start", id]); expect(!denied.ok, "revoked permission blocks real CLI start")
        let removed = try await send(["remove", id]); expect(removed.ok, "real CLI monitoring removal")
        queue.sync {}; expect(actions == ["start", "stop"], "real CLI removal never controls process")
        expect(!state.managed.contains { $0.id == id }, "transport removal persisted and read back")
    }

    /// Both SwiftUI hosts use displayedGroups. Drive their shared Delete action,
    /// the real CLI/socket, and filesystem reconciliation without running a GUI.
    @MainActor
    static func testRemovalLists(_ path: String) async throws {
        let fm = FileManager.default
        let timers = StepTimers()
        let queue = DispatchQueue(label: "test.removal")
        let label = "org.example.removal-dashboard"
        let scan = DiscoveredService(id: ServiceDiscoveryScanner.key("job", label), name: "Removal dashboard", source: "LaunchAgent",
            classification: .observationOnly, reason: "fixture", group: .web,
            endpoints: [DiscoveredEndpoint(proto: "tcp", address: "127.0.0.1", port: 18050)],
            pid: 700, process: "fixture", launchdLabel: label)
        let other = DiscoveredService(id: "port-18051-fixture", name: "Other fixture", source: "Listening port",
            classification: .observationOnly, reason: "fixture", group: .web,
            endpoints: [DiscoveredEndpoint(proto: "tcp", address: "127.0.0.1", port: 18051)])
        let authored = path == "remove-only"
        let manifest = authored
            ? ServiceManifest(id: "org.example.authored", name: "Authored fixture", command: "/usr/bin/true",
                              mode: .cooperative, healthcheck: HealthCheck(type: .tcp, port: 18052))
            : DiscoveryCuration.manifest(for: scan, name: "Watched dashboard")!
        let written = try ManifestStore.writeManifest(manifest)
        let state = ServicesAppState(defaults: MemoryDefaults(), serviceQueue: queue,
            startService: { _ in fatalError("unexpected start") }, stopService: { _ in
                precondition(path == "stop-and-remove", "unexpected stop")
            }, monitorsEnabled: false, refreshTimers: timers, watchManifestFiles: path == "unlink" || path == "target")
        let generation = state.managed.first { $0.id == manifest.id }!.generation
        state.applyScan([scan, other])
        try state.setViewMode(.manual)
        try state.pick(.item(manifest.id))
        state.publishWidgetSnapshot()
        let enabled = Paths.pluginsEnabled + "/" + ManifestStore.fileStem(manifest.id) + ".json"
        expect(WidgetSharedStore.read()?.rows.map(\.id) == [manifest.id], "fixture published before removal")
        let beforeAutomatic = Set(state.automaticEntries.map(\.ref))
        expect(beforeAutomatic.contains(.item(manifest.id)) && beforeAutomatic.contains(.scan(scan.id)) == authored,
               "a configured scan import replaces its discovery row; a separate authored item does not")
        expect(ViewMode.automatic.showsDelete(representedByScan: !authored) == authored,
               "only the unrelated authored item offers Delete in Automatic")
        expect(state.displayedGroups.flatMap(\.entries).map(\.ref) == [.item(manifest.id)], "fixture is visible in the picked list")
        if authored { try state.setViewMode(.automatic) }
        let scanTime = state.lastScanAt!
        var notifications = 0
        let observation = state.objectWillChange.sink { notifications += 1 }
        guard let server = ServicesHubCommandHandler.start(state: state) else { fatalError("isolated control socket refused") }
        defer { server.stop(); observation.cancel() }
        func cli(_ arguments: [String]) async throws -> ControlEnvelope {
            let executable = CommandLine.arguments[1]
            let environment = ProcessInfo.processInfo.environment
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async {
                    do {
                        let process = Process()
                        process.executableURL = URL(fileURLWithPath: executable)
                        process.arguments = arguments + ["--json"]
                        process.environment = environment
                        let pipe = Pipe()
                        process.standardOutput = pipe
                        try process.run()
                        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
                        process.waitUntilExit()
                        let reply = try JSONDecoder().decode(ControlEnvelope.self, from: bytes)
                        precondition(process.terminationStatus == (reply.error?.exit ?? 0))
                        continuation.resume(returning: reply)
                    } catch { continuation.resume(throwing: error) }
                }
            }
        }
        func removeOnDisk(_ file: String) async throws {
            let (events, stream) = AsyncStream.makeStream(of: Void.self)
            let subscribed = state.objectWillChange.sink { stream.yield(()) }
            defer { subscribed.cancel(); stream.finish() }
            // An event timeout is a failure, not a way to make the removal happen.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { stream.finish() }
            try fm.removeItem(atPath: file)
            for await _ in events where state.managed.isEmpty { return }
            expect(false, "\(path): no removal notification from the filesystem watcher")
        }
        switch path {
        case "remove-only": state.deleteService(generation, stopProcess: false)
        case "stop-and-remove":
            state.trustManaged(generation)
            expect(state.setControlAllowed(generation, allowed: true), "fixture is allowed to stop")
            queue.suspend()
            let beforeRemove = notifications
            state.deleteService(generation, stopProcess: true)
            expect(fm.fileExists(atPath: enabled), "pending stop still has its manifest")
            expect(notifications > beforeRemove, "pending removal notifies both views before a new scan")
            state.applyScan([scan, other], at: scanTime)
            queue.resume()
        case "cli":
            let removed = try await cli(["remove", manifest.id])
            expect(removed.ok, "CLI removal succeeded")
        case "unlink":
            try await removeOnDisk(enabled)
        case "target":
            try await removeOnDisk(URL(fileURLWithPath: written.sourcePath).resolvingSymlinksInPath().path)
        default: fatalError("unknown removal path")
        }
        let managedGone = state.managed.isEmpty
        let automaticRefs = state.automaticEntries.map(\.ref)
        let manualRefs = state.manualGroups.flatMap(\.entries).map(\.ref)
        let widgetIDs = WidgetSharedStore.read()?.rows.map(\.id)
        expect(state.lastScanAt == scanTime && timers.active.isEmpty && notifications > 0,
               "removal publishes without a new scan or tick")
        let list = try await cli(["list"])
        guard case .object(let result)? = list.result, case .object(let manual)? = result["myList"] else {
            fatalError("missing CLI list result")
        }
        func rows(_ sections: ControlValue?) -> [[String: ControlValue]] {
            guard case .array(let groups)? = sections else { return [] }
            return groups.flatMap { group -> [[String: ControlValue]] in
                guard case .object(let section) = group, case .array(let rows)? = section["rows"] else { return [] }
                return rows.compactMap { if case .object(let row) = $0 { return row }; return nil }
            }
        }
        let gone = managedGone && result["services"] == .array([])
        let automatic = Set(automaticRefs) == [.scan(scan.id), .scan(other.id)]
            && Set(rows(result["sections"]).compactMap { row -> String? in
                if case .string(let key)? = row["key"] { return key }
                return nil
            }) == [scan.id, other.id]
        let picked = manualRefs == [.item(manifest.id)] && state.manualEntries.first?.entry.missing == true
            && rows(manual["sections"]).first?["missing"] == .bool(true)
        let widget = widgetIDs == []
        print("Removal \(path): configuredGone=\(gone) discoveryOnly=\(automatic) savedPick=\(picked) widgetUpdated=\(widget)")
        expect(gone && automatic && picked && widget, "\(path) fails to reconcile the removal")
        state.applyScan([scan, other])
        expect(!state.automaticEntries.contains { $0.ref == .item(manifest.id) }, "a fresh scan cannot restore the managed row")
        expect(state.curatedDiscovery.map(\.id) == [scan.id, other.id] && state.curatedDiscovery.allSatisfy { !$0.inList },
               "read-only discovery still reports the external job")
        if path == "stop-and-remove" {
            // The serial stop worker has enqueued its main-thread delete before
            // this barrier resumes. Verify final disk state as well as immediate UI state.
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                queue.async { DispatchQueue.main.async { done.resume() } }
            }
        }
        expect(!fm.fileExists(atPath: enabled), "the enabled manifest no longer resolves on disk")
        let relaunched = ServicesAppState(defaults: MemoryDefaults(), monitorsEnabled: false)
        relaunched.applyScan([scan, other])
        expect(relaunched.managed.isEmpty && !relaunched.automaticEntries.contains { $0.ref == .item(manifest.id) },
               "relaunch and rescan do not restore the configured service")
    }

    /// Exercise the shared row menu predicates and the real model methods used
    /// by both native and Retro menus. No AppKit window or real job is needed.
    @MainActor
    static func testRowMenuActions() throws {
        let defaults = MemoryDefaults()
        let job = DiscoveredService(id: "job-menu-fixture", name: "Scanned dashboard", source: "LaunchAgent",
            classification: .observationOnly, reason: "fixture", launchdLabel: "org.example.menu-fixture")
        let item = ServiceManifest(id: "org.example.menu-item", name: "Configured fixture", command: "/usr/bin/true",
                                   mode: .cooperative, healthcheck: HealthCheck(type: .pgrep, patterns: ["fixture"]))
        try ManifestStore.writeManifest(item)
        let state = ServicesAppState(defaults: defaults, monitorsEnabled: false)
        state.applyScan([job])
        expect(state.viewMode == .automatic, "using the default Automatic view")
        for mode in ViewMode.allCases {
            expect(mode.showsDelete(representedByScan: false), "an unmatched item can be deleted in both modes")
            expect(mode.showsDelete(representedByScan: true) == (mode == .manual),
                   "a currently matched item can only be deleted in Manual")
        }
        let targets: [(CurationTarget, AutomaticEntry.Ref, String)] = [
            (.item(item.id), .item(item.id), item.name), (.scan(job.id), .scan(job.id), job.name)
        ]
        for (target, _, _) in targets {
            expect(state.rename(target, to: "Custom fixture"), "the menu saves a display name")
            state.setFavorite(target, true)
            state.setHidden(target, true)
        }
        let relaunched = ServicesAppState(defaults: defaults, monitorsEnabled: false)
        relaunched.applyScan([job])
        for (target, ref, original) in targets {
            let row = relaunched.automaticEntries.first { $0.ref == ref }
            expect(row?.name == "Custom fixture" && row?.hidden == true && row?.favorite == true,
                   "Rename, Hide and Favorites survive relaunch and a new scan")
            expect(!relaunched.automaticGroups.flatMap(\.entries).contains { $0.ref == ref }, "hidden in Automatic")
            relaunched.setHidden(target, false)
            expect(relaunched.rename(target, to: nil), "Restore Original Name clears the override")
            expect(relaunched.automaticGroups.flatMap(\.entries).contains { $0.ref == ref && $0.name == original },
                   "Show and Restore return the original row")
        }
        expect(relaunched.managed.map(\.id) == [item.id], "display actions never change what is monitored")
        try relaunched.setViewMode(.manual)
        relaunched.setPicked(.item(item.id), false) // same action as Remove from my list
        expect(relaunched.displayedGroups.flatMap(\.entries).isEmpty, "unpick removes the row in Manual immediately")
        let reopened = ServicesAppState(defaults: defaults, monitorsEnabled: false)
        expect(reopened.viewMode == .manual && reopened.manualEntries.isEmpty && reopened.managed.map(\.id) == [item.id],
               "unpick lasts across relaunch without removing the manifest")
        try reopened.setViewMode(.automatic)
        expect(reopened.displayedGroups.flatMap(\.entries).map(\.ref) == [.item(item.id)],
               "Automatic does not consult Manual picks")
        try reopened.setViewMode(.manual)
        expect(reopened.discoveryResults.isEmpty, "the reopened picker has not scanned")
        reopened.setHidden(.item(item.id), true)
        let beforePick = reopened.managed.map(\.generation)
        expect(reopened.unpickedConfiguredServices.map(\.id) == [item.id], "even hidden configured services can be picked without a scan")
        reopened.setPicked(.item(item.id), true) // the configured-service Pick button
        expect(reopened.manualEntries.map(\.entry.ref) == [.item(item.id)] && reopened.unpickedConfiguredServices.isEmpty,
               "re-picking removes the item from the picker and returns it to My List")
        expect(reopened.managed.map(\.generation) == beforePick && reopened.discoveryResults.isEmpty,
               "picking does not edit manifests or start a scan")
        let repicked = ServicesAppState(defaults: defaults, monitorsEnabled: false)
        expect(repicked.manualEntries.map(\.entry.ref) == [.item(item.id)], "the re-pick persists after relaunch")

        try reopened.setViewMode(.automatic)
        reopened.setHidden(.item(item.id), false)
        reopened.applyScan([job])
        try reopened.addFromScan(job.id, trust: true)
        let originalID = DiscoveryCuration.manifestID(for: job)
        let original = reopened.managed.first { $0.id == originalID }!
        expect(reopened.unpickedConfiguredServices.map(\.id) == [original.id], "an unpicked configured scan match is offered too")
        try reopened.changeMyList { try $0.pick(.scan(job.id)) }
        expect(reopened.unpickedConfiguredServices.isEmpty, "a stored scan pick already representing the item is not offered twice")
        reopened.duplicateService(original.generation)
        let draft = reopened.formModel!
        expect(draft.isValid, "the prefilled duplicate can be saved under its default ID")
        reopened.saveFromForm(draft)
        let copy = reopened.managed.first { $0.id == original.id + "-copy" }!
        let matched = Set(DiscoveryCuration.displayedItemIDs(discovery: reopened.discoveryResults,
                                                            manifests: reopened.managed.map(\.manifest)).values)
        expect(matched == [original.id], "the scan maps to the original, not its form-saved duplicate")
        expect(reopened.viewMode.showsDelete(representedByScan: matched.contains(copy.id)), "the duplicate can be deleted in Automatic")
        reopened.deleteService(copy.generation, stopProcess: false)
        expect(Set(reopened.managed.map(\.id)) == [item.id, original.id], "Remove Only deletes just the duplicate")

        let queue = DispatchQueue(label: "test.explicit-row-actions")
        var actions: [String] = []
        func controlState() -> ServicesAppState {
            ServicesAppState(defaults: defaults, serviceQueue: queue, startService: { _ in actions.append("start") },
                             stopService: { _ in actions.append("stop") }, monitorsEnabled: false)
        }
        let explicit = controlState()
        let jobRow = explicit.managed.first { $0.id == original.id }!
        expect(!jobRow.running && explicit.setControlAllowed(jobRow.generation, allowed: true), "authorized job health reads off")
        expect(explicit.requestManaged(jobRow.generation, start: false), "Request Stop accepts an explicit direction even when off")
        queue.sync {}
        expect(actions == ["stop"], "Request Stop only sends Stop")
        let switched = controlState()
        switched.toggleManaged(jobRow.generation)
        queue.sync {}
        expect(actions == ["stop", "start"], "the same off job's switch requests Start, not Stop")
        print("Row menu actions: PASS (mode policy, durable curation and re-pick, mapped Delete, explicit Stop)")
    }

    /// Show in Dock / Show in menu bar through the real app state: it reads
    /// (and migrates) its own injected defaults, never `.standard`, and the
    /// Settings bindings can leave both off without changing the other choice.
    @MainActor
    static func testPresence() {
        let fresh = MemoryDefaults()
        let newInstall = ServicesAppState(defaults: fresh, monitorsEnabled: false)
        expect(newInstall.presence == AppPresence(showInDock: false, showInMenuBar: true), "new install: menu bar on, Dock off")

        let dockUser = MemoryDefaults()
        dockUser.set(false, forKey: "ui.showMenuBarIcon")
        let state = ServicesAppState(defaults: dockUser, monitorsEnabled: false)
        expect(state.presence == AppPresence(showInDock: true, showInMenuBar: false), "1.3.2 icon-off user keeps Dock only")
        expect(dockUser.object(forKey: "ui.showMenuBarIcon") == nil, "legacy key migrated away")

        state.showInDockBinding.wrappedValue = false
        expect(!state.presence.showInMenuBar && !state.presence.showInDock, "Dock off leaves both off")
        expect(dockUser.object(forKey: AppPresence.showInMenuBarKey) as? Bool == false
               && dockUser.object(forKey: AppPresence.showInDockKey) as? Bool == false, "switch changes persist")
        state.showInMenuBarBinding.wrappedValue = false
        expect(!state.presence.showInDock && !state.presence.showInMenuBar, "menu bar off leaves Dock off")
        state.showInMenuBarBinding.wrappedValue = true
        expect(!state.presence.showInDock && state.presence.showInMenuBar, "menu bar on leaves Dock off")
        state.showInDockBinding.wrappedValue = true
        expect(state.presence.showInDock && state.presence.showInMenuBar, "both on")
        state.showInDockBinding.wrappedValue = false
        expect(state.presence == AppPresence.newInstall, "Dock off with menu bar on stays menu bar only")
    }

    static func testRetryBudget() {
        var budget = RespawnBudget(lastAttempt: Date(timeIntervalSince1970: 0))
        var now = Date(timeIntervalSince1970: 0)
        for delay in [10.0, 20, 40, 80, 160] {
            expect(budget.delay == delay, "retry delay doubles")
            expect(!budget.admit(now: now.addingTimeInterval(delay - 0.1)), "retry cannot fire early")
            now = now.addingTimeInterval(delay)
            expect(budget.admit(now: now), "retry is admitted at deadline")
        }
        expect(budget.exhausted && !budget.admit(now: now.addingTimeInterval(10000)), "retry ceiling is final")
    }

    @MainActor
    static func testReadOnlyAndQueuedAuthority() throws {
        let defaults = MemoryDefaults()
        let queue = DispatchQueue(label: "test.authority")
        var actions: [String] = []
        let legacy = try JSONDecoder().decode(ServiceManifest.self, from: Data(#"{"id":"org.example.legacy-gateway","name":"Gateway","autostart":true,"restart":"always","launchd":{"label":"org.example.fixture-never-call-launchctl"},"healthcheck":{"type":"pgrep","patterns":["fixture-only"]}}"#.utf8))
        try ManifestStore.writeManifest(legacy)
        defaults.set(true, forKey: ServicesAppState.manifestWantedKey(legacy.id))
        let state = ServicesAppState(defaults: defaults, serviceQueue: queue,
            startService: { actions.append("start:" + $0.id) }, stopService: { actions.append("stop:" + $0.id) }, monitorsEnabled: false)
        let row = state.managed.first { $0.id == legacy.id }!
        state.trustManaged(row.generation)
        state.autoStartSupervisedServices()
        state.maybeRespawn(row, restart: "always", isRunning: false)
        state.toggleManaged(row.generation)
        expect(!state.requestManaged(row.generation, start: false), "legacy gateway cannot stop")
        state.deleteService(row.generation, stopProcess: true)
        queue.sync {}
        expect(actions.isEmpty, "upgraded legacy KeepAlive gateway with wanted=true never starts/stops/kickstarts")
        expect(state.managed.contains { $0.id == legacy.id }, "Stop & Remove refused for observe-only")
        state.deleteService(row.generation, stopProcess: false)
        expect(actions.isEmpty, "remove-only never touches launchd")

        for mode in [ServiceMode.supervised, .cooperative] {
            for start in [true, false] {
                for revoke in ["trust", "bytes", "opt-out", "remove"] {
                    let id = "org.example.queued-\(mode.rawValue)-\(start)-\(revoke)"
                    let fixture = ServiceManifest(id: id, name: "Queued", command: "/usr/bin/true", mode: mode, healthcheck: HealthCheck(type: .pidfile))
                    try ManifestStore.writeManifest(fixture)
                    state.reloadManaged()
                    let gen = state.managed.first { $0.id == id }!.generation
                    state.trustManaged(gen)
                    expect(state.setControlAllowed(gen, allowed: true), "trusted fixture opts in")
                    queue.suspend()
                    expect(state.requestManaged(gen, start: start), "admit requested action before revocation")
                    switch revoke {
                    case "trust": defaults.set(nil, forKey: ServicesAppState.trustKey(id))
                    case "bytes":
                        let target = URL(fileURLWithPath: gen.sourcePath).resolvingSymlinksInPath()
                        let data = try Data(contentsOf: target)
                        try (data + Data([32])).write(to: target)
                    case "opt-out": expect(state.setControlAllowed(gen, allowed: false), "opt out while queued")
                    default: state.deleteService(gen, stopProcess: false)
                    }
                    queue.resume(); queue.sync {}
                    expect(actions.isEmpty, "\(mode) \(start ? "start" : "stop") rechecks \(revoke) at execution")
                    state.reloadManaged()
                    if let current = state.managed.first(where: { $0.id == id }) { state.deleteService(current.generation, stopProcess: false) }
                }
            }
        }
        let retry = ServiceManifest(id: "org.example.retry", name: "Retry", command: "/usr/bin/false", mode: .supervised, healthcheck: HealthCheck(type: .pidfile))
        try ManifestStore.writeManifest(retry)
        state.reloadManaged()
        let retryRow = state.managed.first { $0.id == retry.id }!
        state.trustManaged(retryRow.generation)
        _ = state.setControlAllowed(retryRow.generation, allowed: true)
        _ = state.requestManaged(retryRow.generation, start: true)
        queue.sync {}; actions.removeAll()
        let current = state.managed.first { $0.id == retry.id }!
        let now = Date().addingTimeInterval(1000)
        for step in 0..<8 { state.maybeRespawn(current, restart: "always", isRunning: false, now: now.addingTimeInterval(Double(step) * 1000)) }
        queue.sync {}
        expect(actions.count == 5, "supervised retries stop at five")
        expect(state.managed.first { $0.id == retry.id }!.fault?.contains("limit") == true, "ceiling surfaces a fault")
        state.deleteService(current.generation, stopProcess: false)
    }

    @MainActor
    static func testAgentCommands() throws {
        let defaults = MemoryDefaults()
        let queue = DispatchQueue(label: "test.agent")
        var actions: [String] = []
        let state = ServicesAppState(defaults: defaults, serviceQueue: queue,
            startService: { actions.append("start:" + $0.id) }, stopService: { actions.append("stop:" + $0.id) }, monitorsEnabled: false)
        let fixture = ServiceManifest(id: "org.example.agent", name: "Agent", command: "/usr/bin/true", mode: .supervised, healthcheck: HealthCheck(type: .pidfile))
        let path = Paths.home + "/agent-import.json"
        let bytes = try JSONEncoder().encode(fixture)
        try bytes.write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        func reply(_ words: [String]) throws -> ControlEnvelope { state.controlReply(try ControlRequest.parse(words)) }
        defaults.set(ManifestStore.sha256(bytes), forKey: ServicesAppState.trustKey(fixture.id))
        expect(try! reply(["add", path]).ok, "agent imports file")
        let row = state.managed.first { $0.id == fixture.id }!
        expect(!row.trusted && !row.canControl, "agent import clears historical trust and is observe-only")
        expect(try! Data(contentsOf: URL(fileURLWithPath: row.sourcePath)) == bytes, "import preserves exact bytes")
        expect(!(try! reply(["import", path])).ok, "duplicate import is refused without replacement")
        for words in [["control", fixture.id, "on", "--yes"], ["start", fixture.id], ["stop", fixture.id]] {
            expect(!(try! reply(words)).ok, "untrusted mutation is refused")
        }
        state.trustManaged(row.generation)
        expect(!(try! reply(["start", fixture.id])).ok, "trust alone is not control")
        let forged = ControlRequest(schema: "services-hub-control/1", command: "control", id: fixture.id, allowControl: true, confirm: false)
        let forgedReply = state.controlReply(forged)
        expect(!forgedReply.ok && forgedReply.error?.exit == 4 && forgedReply.error?.code == "confirmation_required",
               "wire clients cannot bypass confirmation (#31: exit 4)")
        // #31: control on without --yes is refused with exit 4 by the app too, and opts nothing in.
        let bare = try! reply(["control", fixture.id, "on"])
        expect(!bare.ok && bare.error?.exit == 4 && bare.error?.code == "confirmation_required"
               && bare.error?.message.contains("this grants control: check with the user first") == true,
               "control on without --yes: exit 4, grants-control warning")
        expect(!(state.managed.first { $0.id == fixture.id }!.controlAllowed), "nothing opted in without --yes")
        expect(try! reply(["control", fixture.id, "on", "--yes"]).ok, "explicit trusted opt-in succeeds")
        queue.sync {}; expect(actions.isEmpty, "opt-in never starts a service")
        expect(try! reply(["start", fixture.id]).ok, "explicit agent start accepted")
        queue.sync {}; expect(actions == ["start:" + fixture.id], "start reaches lifecycle exactly once")
        expect(try! reply(["control", fixture.id, "on", "--yes"]).ok, "repeated opt-in is idempotent")
        expect(defaults.bool(forKey: ServicesAppState.manifestWantedKey(fixture.id)), "repeated opt-in preserves fresh intent")
        expect(try! reply(["stop", fixture.id]).ok, "explicit agent stop accepted")
        queue.sync {}; expect(actions.last == "stop:" + fixture.id, "stop reaches lifecycle")
        actions.removeAll()
        expect(try! reply(["control", fixture.id, "off"]).ok, "agent can revoke control without stopping")
        expect(try! reply(["remove", fixture.id]).ok, "agent removes monitoring")
        queue.sync {}; expect(actions.isEmpty, "revoke and remove never kill")
        expect(!state.managed.contains { $0.id == fixture.id }, "removed item readback")
        expect(try! reply(["import", path]).ok, "same-id reimport succeeds")
        let again = state.managed.first { $0.id == fixture.id }!
        expect(!again.trusted && !again.canControl, "reimport cannot reuse permissions")
        state.deleteService(again.generation, stopProcess: false)
    }

    /// Scan, add-from-scan, rename and hide over the control protocol, with
    /// synthetic scan results only (no lsof/launchctl, no lifecycle action).
    @MainActor
    static func testScanCurationCommands() throws {
        let defaults = MemoryDefaults()
        let queue = DispatchQueue(label: "test.scan")
        var actions: [String] = []
        let state = ServicesAppState(defaults: defaults, serviceQueue: queue,
            startService: { actions.append("start:" + $0.id) }, stopService: { actions.append("stop:" + $0.id) }, monitorsEnabled: false)
        let tcp = { (address: String, port: Int) in DiscoveredEndpoint(proto: "tcp", address: address, port: port) }
        let items = [
            DiscoveredService(id: "port-8080-python3-12", name: "python3.12", source: "Listening port", classification: .observationOnly,
                              reason: "fixture", group: .web, endpoints: [tcp("*", 8080)], pid: 501, process: "python3.12"),
            DiscoveredService(id: "job-org-example-gateway", name: "org.example.gateway", source: "launchd job", classification: .potentiallyImportable,
                              reason: "fixture", group: .bots, endpoints: [tcp("127.0.0.1", 8642)], pid: 502, process: "python3",
                              launchdLabel: "org.example.gateway"),
            DiscoveredService(id: "port-7000-controlcenter", name: "ControlCenter", source: "Listening port", classification: .protectedSystem,
                              reason: "fixture", group: .web, system: true, endpoints: [tcp("*", 7000)], pid: 503, process: "ControlCenter"),
        ]
        func reply(_ words: [String], scanned: [DiscoveredService]? = nil) -> ControlEnvelope {
            state.controlReply(try! ControlRequest.parse(words), scanned: scanned)
        }
        func keys(_ envelope: ControlEnvelope) -> [String] {
            guard case .object(let o)? = envelope.result, case .array(let rows)? = o["results"] else { return [] }
            return rows.compactMap { if case .object(let r) = $0, case .string(let k)? = r["key"] { return k }; return nil }
        }
        func field(_ envelope: ControlEnvelope, _ key: String, _ name: String) -> ControlValue? {
            guard case .object(let o)? = envelope.result, case .array(let rows)? = o["results"] ?? o["services"] else { return nil }
            for case .object(let r) in rows where r["key"] == .string(key) || r["id"] == .string(key) { return r[name] }
            return nil
        }
        let scan = reply(["scan"], scanned: items)
        expect(scan.ok && keys(scan) == ["port-8080-python3-12", "job-org-example-gateway"], "default scan hides system rows")
        expect(keys(reply(["scan", "--system"])).count == 3, "--system shows Apple/system rows from the last scan")
        expect(field(scan, "job-org-example-gateway", "launchdLabel") == .string("org.example.gateway"), "scan exports the attributed label")
        expect(field(scan, "port-8080-python3-12", "pid") == .int(501), "scan keeps the pid")

        expect(reply(["rename", "port-8080-python3-12", "Open WebUI"]).ok, "scan results can be renamed")
        expect(field(reply(["scan"]), "port-8080-python3-12", "name") == .string("Open WebUI"), "rename shows on the next scan")
        expect((try? ControlRequest.parse(["rename", "port-8080-python3-12", "token=abc"])) == nil, "credential-shaped names are a usage error")
        expect(reply(["hide", "job-org-example-gateway"]).ok, "scan results can be hidden")
        expect(keys(reply(["scan"])) == ["port-8080-python3-12"], "hidden rows leave the default scan")
        expect(keys(reply(["scan", "--hidden"])).contains("job-org-example-gateway"), "--hidden brings them back")
        expect(reply(["unhide", "job-org-example-gateway"]).ok, "unhide")
        expect(reply(["hide", "port-1-nothing"]).error?.exit == 6, "unknown targets are not found")

        // Add from scan: read-only, untrusted from the CLI, carries the owner's name.
        let added = reply(["add", "--scan", "port-8080-python3-12"])
        expect(added.ok, "a scan result can be added")
        let observed = state.managed.first { $0.id == "scan.port-8080-python3-12" }
        expect(observed?.name == "Open WebUI" && observed?.manifest.observe != nil, "observe-only item uses the owner's name")
        expect(observed?.canControl == false && observed?.needsReview == false, "observe-only needs no review and has no control")
        expect(!reply(["add", "--scan", "port-8080-python3-12"]).ok, "adding twice is refused")
        expect(!keys(reply(["scan"])).contains("port-8080-python3-12"), "added rows leave the default scan")
        state.trustManaged(observed!.generation)
        expect(!reply(["control", "scan.port-8080-python3-12", "on", "--yes"]).ok, "observe-only can never be opted into control")
        expect(!reply(["start", "scan.port-8080-python3-12"]).ok, "observe-only can never be started")

        expect(reply(["add", "--scan", "job-org-example-gateway"]).ok, "a launchd job can be added")
        let job = state.managed.first { $0.id == "scan.job-org-example-gateway" }!
        expect(job.manifest.launchd?.label == "org.example.gateway" && !job.trusted && !job.canControl, "CLI-added job is untrusted and observe-only")
        expect(!reply(["control", job.id, "on", "--yes"]).ok, "control needs the app's trust review first")
        state.trustManaged(job.generation)
        expect(reply(["control", job.id, "on", "--yes"]).ok, "trusted launchd items can be opted in (managed)")
        queue.sync {}; expect(actions.isEmpty, "adding, trusting and opting in never start or stop anything")

        // Rename/hide list items: display only, trust and permission survive.
        let before = state.managed.first { $0.id == job.id }!
        expect(reply(["rename", job.id, "Gateway"]).ok && reply(["hide", job.id]).ok, "list items rename and hide")
        let after = state.managed.first { $0.id == job.id }!
        expect(after.generation == before.generation && after.canControl, "rename/hide never rewrite the manifest or drop control")
        let list = reply(["list"])
        expect(field(list, job.id, "name") == .string("Gateway") && field(list, job.id, "hidden") == .bool(true), "list reports names and hidden flags")
        expect(field(list, observed!.id, "controlChannel") == .string("none") && field(list, job.id, "controlChannel") == .string("launchd"), "list reports the control channel")
        expect(!state.visibleManaged.contains { $0.id == job.id } && state.hiddenManagedCount == 1, "hidden rows leave the dashboard")
        state.showHiddenServices = true
        expect(state.visibleManaged.contains { $0.id == job.id }, "Show hidden brings them back")
        expect(reply(["rename", job.id, "--clear"]).ok && state.managed.first { $0.id == job.id }?.name == "org.example.gateway", "--clear restores the manifest name")
        for row in state.managed { state.deleteService(row.generation, stopProcess: false) }
        queue.sync {}; expect(actions.isEmpty, "removal never stops anything")
    }

    /// #31: `trust`/`untrust` need --yes and store exactly what the Trust
    /// button stores; `edit` replaces through the editor's path and leaves the
    /// new generation untrusted; `settings` covers every Settings control;
    /// `quit` asks the app to quit. Nothing here starts or stops a service.
    @MainActor
    static func testTrustEditSettingsAndQuit() async throws {
        let defaults = MemoryDefaults()
        let queue = DispatchQueue(label: "test.trust-cli")
        var actions: [String] = []
        let state = ServicesAppState(defaults: defaults, serviceQueue: queue,
            startService: { actions.append("start:" + $0.id) }, stopService: { actions.append("stop:" + $0.id) }, monitorsEnabled: false)
        func reply(_ words: [String]) -> ControlEnvelope { state.controlReply(try! ControlRequest.parse(words)) }
        func object(_ envelope: ControlEnvelope) -> [String: ControlValue] {
            if case .object(let fields)? = envelope.result { return fields }
            return [:]
        }
        func row(_ id: String) -> ManagedServiceState { state.managed.first { $0.id == id }! }
        let viaCLI = ServiceManifest(id: "org.example.trust-cli", name: "Trust fixture", command: "/usr/bin/true", mode: .supervised,
                                     healthcheck: HealthCheck(type: .pidfile))
        let viaButton = ServiceManifest(id: "org.example.trust-button", name: "Trust fixture", command: "/usr/bin/true", mode: .supervised,
                                        healthcheck: HealthCheck(type: .pidfile))
        try ManifestStore.writeManifest(viaCLI)
        try ManifestStore.writeManifest(viaButton)
        state.reloadManaged()

        // Without --yes: exit 4, the warning, nothing stored; a socket peer cannot skip it.
        for words in [["trust", viaCLI.id], ["untrust", viaCLI.id]] {
            let refused = reply(words)
            expect(refused.error?.exit == 4 && refused.error?.code == "confirmation_required", "\(words[0]) without --yes is refused with exit 4")
            expect(refused.error?.message.contains("check with the user first") == true, "\(words[0]) refusal says to check with the user")
        }
        expect(reply(["trust", viaCLI.id]).error?.message.contains("this lets the tool start and stop this service: check with the user first") == true,
               "trust refusal carries the #31 warning")
        expect(defaults.string(forKey: ServicesAppState.trustKey(viaCLI.id)) == nil && !row(viaCLI.id).trusted, "nothing trusted without --yes")
        let forged = ControlRequest(schema: "services-hub-control/1", command: "trust", id: viaCLI.id)
        expect(state.controlReply(forged).error?.exit == 4, "a wire request without --yes is refused too")
        expect(reply(["trust", "org.example.missing", "--yes"]).error?.exit == 6, "trusting an unknown id is not found")

        // With --yes: the same stored state as the app's Trust button.
        let trusted = reply(["trust", viaCLI.id, "--yes"])
        expect(trusted.ok && object(trusted)["trusted"] == .bool(true) && object(trusted)["processAction"] == .string("none"),
               "trust --yes trusts and starts nothing")
        state.trustManaged(row(viaButton.id).generation)
        for id in [viaCLI.id, viaButton.id] {
            let current = row(id)
            expect(defaults.string(forKey: ServicesAppState.trustKey(id)) == current.contentHash && current.trusted
                   && !current.controlAllowed && !current.wanted && !current.canControl,
                   "\(id): trust stores the exact-bytes hash only; control stays a separate opt-in")
        }
        expect(defaults.object(forKey: ServicesAppState.controlKey(viaCLI.id)) == nil
               && defaults.object(forKey: ServicesAppState.controlKey(viaButton.id)) == nil, "trust never writes control permission")
        expect(!reply(["start", viaCLI.id]).ok, "trust alone is not control")
        expect(reply(["control", viaCLI.id, "on", "--yes"]).ok, "a CLI-trusted item can be opted in")

        // untrust --yes: trust and control permission gone, nothing stopped, no revival on re-trust.
        let untrusted = reply(["untrust", viaCLI.id, "--yes"])
        expect(untrusted.ok && !row(viaCLI.id).trusted && !row(viaCLI.id).controlAllowed, "untrust withdraws trust and control")
        expect(defaults.object(forKey: ServicesAppState.trustKey(viaCLI.id)) == nil
               && defaults.object(forKey: ServicesAppState.controlKey(viaCLI.id)) == nil, "untrust clears both stored approvals")
        expect(!reply(["start", viaCLI.id]).ok, "an untrusted item cannot be started")
        expect(reply(["trust", viaCLI.id, "--yes"]).ok && !row(viaCLI.id).controlAllowed, "trusting again does not revive the old opt-in")

        // Observe-only items show no Trust button: nothing to trust from the CLI either.
        let tcp = DiscoveredEndpoint(proto: "tcp", address: "*", port: 8090)
        state.applyScan([DiscoveredService(id: "port-8090-node", name: "node", source: "Listening port", classification: .observationOnly,
                                           reason: "fixture", group: .web, endpoints: [tcp], pid: 601, process: "node")])
        expect(reply(["add", "--scan", "port-8090-node"]).ok, "fixture observe-only item added")
        let observeOnly = reply(["trust", "scan.port-8090-node", "--yes"])
        expect(observeOnly.error?.code == "nothing_to_trust" && observeOnly.error?.exit == 5, "observe-only items have nothing to trust")

        // edit: the editor's replace, same id only, new generation untrusted and not opted in.
        expect(reply(["trust", viaCLI.id, "--yes"]).ok && reply(["control", viaCLI.id, "on", "--yes"]).ok, "re-opted fixture")
        let before = row(viaCLI.id).generation
        let editPath = Paths.home + "/agent-edit.json"
        defer { try? FileManager.default.removeItem(atPath: editPath) }
        let edited = ServiceManifest(id: viaCLI.id, name: "Trust fixture edited", command: "/usr/bin/true", mode: .supervised,
                                     healthcheck: HealthCheck(type: .pidfile))
        try JSONEncoder().encode(edited).write(to: URL(fileURLWithPath: editPath))
        let editReply = reply(["edit", viaCLI.id, editPath])
        let after = row(viaCLI.id)
        expect(editReply.ok && after.manifest.name == "Trust fixture edited" && after.generation != before, "edit publishes a new generation")
        expect(!after.trusted && !after.controlAllowed && !after.canControl, "an edited manifest is untrusted and not opted in")
        expect(state.managed.filter { $0.id == viaCLI.id }.count == 1, "edit replaces, never duplicates")
        let otherID = ServiceManifest(id: "org.example.other-id", name: "Other", command: "/usr/bin/true", healthcheck: HealthCheck(type: .pidfile))
        try JSONEncoder().encode(otherID).write(to: URL(fileURLWithPath: editPath))
        expect(reply(["edit", viaCLI.id, editPath]).error?.exit == 5 && !state.managed.contains { $0.id == otherID.id },
               "edit refuses a manifest with another id")
        expect(reply(["edit", viaCLI.id, Paths.home + "/missing.json"]).error?.exit == 5, "edit refuses an unreadable file")
        queue.sync {}
        expect(actions.isEmpty, "trust, untrust and edit never start or stop anything")

        // settings: every Settings control, read and written as the app's own control does.
        let initial = object(reply(["settings"]))
        let expectedKeys = Set(ControlRequest.settingValues.map { ControlRequest.settingKey($0.name) } + ["processAction"])
        expect(Set(initial.keys) == expectedKeys, "settings reports one value per setting")
        let defaultsShown: [String: String] = ["autoRefresh": "off", "theme": "retro", "accent": "app", "crtSweep": "on", "menuBarIconColour": "on",
                                               "showInDock": "off", "showInMenuBar": "on", "showSystem": "off", "launchAtLogin": "off"]
        for (key, value) in defaultsShown { expect(initial[key] == .string(value), "default \(key) is \(value)") }
        for (name, values) in ControlRequest.settingValues where name != "launch-at-login" {
            for value in values {
                let changed = reply(["settings", name, value])
                expect(changed.ok && object(changed)[ControlRequest.settingKey(name)] == .string(value), "settings \(name) \(value) reads back")
            }
        }
        expect(defaults.string(forKey: ServicesAppState.themeKey) == "standard" && defaults.string(forKey: ServicesAppState.accentKey) == "system"
               && defaults.object(forKey: ServicesAppState.crtSweepKey) as? Bool == false
               && defaults.object(forKey: ServicesAppState.colouredMenuBarIconKey) as? Bool == false,
               "appearance settings land under the theme kit's keys")
        expect(!state.presence.showInDock && !state.presence.showInMenuBar && !state.showSystemDiscovery && state.autoRefresh == .every6h,
               "presence, scan and refresh settings go through the app's own state")
        expect(reply(["settings", "auto-refresh", "off"]).ok && state.autoRefresh == .off, "back to no background scans")
        let login = reply(["settings", "launch-at-login", "on"])
        expect(login.ok && object(login)["launchAtLogin"] == .string("off"), "launch at login reports the login item's real status (snaps back like the switch)")
        let invalid = ControlRequest(schema: "services-hub-control/1", command: "settings", id: nil, setting: "theme", value: "blue")
        expect(state.controlReply(invalid).error?.exit == 2, "an unknown value is a usage error")

        // quit: the menu's Quit, after the reply.
        var quits = 0
        state.quitApp = { quits += 1 }
        let quit = reply(["quit"])
        expect(quit.ok && quits == 0, "quit replies before quitting")
        try await Task.sleep(nanoseconds: 700_000_000)
        expect(quits == 1, "quit asks the app to quit once")
        queue.sync {}
        expect(actions.isEmpty, "settings and quit never start or stop anything")
        for current in state.managed { state.deleteService(current.generation, stopProcess: false) }
    }

    @MainActor
    static func testLosslessEdit() throws {
        let m = ServiceManifest(id: "org.example.lossless", name: "Imported", category: "  group  ",
            cwd: "/some path/ ", command: "/usr/bin/true",
            args: ["  padded  ", "", "embedded\nnewline", "\t"], env: ["VALUE": " tail \nnext "],
            stop: StopSpec(strategy: "sigkill", timeoutSeconds: 23, fallback: "pgrep"),
            healthcheck: HealthCheck(type: .http, url: "http://localhost:9090/", expectStatus: nil,
                match: "substring", intervalSeconds: 17, timeoutSeconds: 4, startPeriodSeconds: 42))
        let generation = ManifestGeneration(id: m.id, sourcePath: "/fixture", contentHash: "fixture", filesystemIdentity: "fixture")
        let form = ServiceFormModel(editing: m, generation: generation)
        form.name = "Renamed"
        let saved = form.build()
        expect(saved.args == m.args, "name edit preserves exact argv including empty and newline arguments")
        expect(saved.env == m.env && saved.cwd == m.cwd && saved.category == m.category, "untouched text values preserved")
        expect(saved.mode == nil && saved.restart == nil, "omitted lifecycle settings stay omitted")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let savedStop = try encoder.encode(saved.stop)
        let originalStop = try encoder.encode(m.stop)
        expect(savedStop == originalStop, "advanced stop settings preserved")
        expect(saved.healthcheck.intervalSeconds == 17 && saved.healthcheck.timeoutSeconds == 4 && saved.healthcheck.startPeriodSeconds == 42,
               "advanced health settings preserved")
        expect(saved.healthcheck.expectStatus == nil && saved.healthcheck.match == "substring", "optional health values preserved")
        form.url = "http://localhost:9091/health"
        let changed = form.build()
        expect(changed.healthcheck.url == form.url && changed.healthcheck.startPeriodSeconds == 42, "health field edit retains advanced settings")
        form.argsText = " new \n\nlast "
        expect(form.build().args == [" new ", "", "last "], "explicit argv edits retain whitespace and empty lines")
    }

    /// #31 `secret <id> set|remove <NAME> --yes`: the editor's Keychain field as
    /// a command. Synthetic values and an in-memory store only: the login
    /// Keychain is never read or written.
    @MainActor
    static func testSecretCommand() throws {
        let defaults = MemoryDefaults()
        let queue = DispatchQueue(label: "test.secret-cli")
        var actions: [String] = []
        let state = ServicesAppState(defaults: defaults, serviceQueue: queue,
            startService: { actions.append("start:" + $0.id) }, stopService: { actions.append("stop:" + $0.id) }, monitorsEnabled: false)
        let keychain = MemoryKeychain()
        state.secretKeychain = keychain
        let values = ["synthetic-value-one", "synthetic-value-two", "synthetic-value-three"]
        let fixture = ServiceManifest(id: "org.example.vault-cli", name: "Vault fixture", command: "/usr/bin/true", mode: .supervised,
                                      healthcheck: HealthCheck(type: .pidfile))
        let account = fixture.id + "::BOT_TOKEN"
        try ManifestStore.writeManifest(fixture)
        state.reloadManaged()
        func row() -> ManagedServiceState { state.managed.first { $0.id == fixture.id }! }
        func object(_ envelope: ControlEnvelope) -> [String: ControlValue] {
            if case .object(let fields)? = envelope.result { return fields }
            return [:]
        }
        func manifestBytes() -> Data { try! Data(contentsOf: URL(fileURLWithPath: row().sourcePath)) }
        // Every reply ever produced, as the wire would carry it.
        var transcript = ""
        func reply(_ request: ControlRequest) -> ControlEnvelope {
            let envelope = state.controlReply(request)
            transcript += String(decoding: try! JSONEncoder().encode(envelope), as: UTF8.self)
            return envelope
        }
        func secret(_ action: String, _ name: String = "BOT_TOKEN", value: String? = nil, yes: Bool = true, id: String? = nil) -> ControlEnvelope {
            var request = try! ControlRequest.parse(["secret", id ?? fixture.id, action, name] + (yes ? ["--yes"] : []))
            request.secretValue = value
            return reply(request)
        }

        // Refused without --yes: exit 4, nothing stored, the manifest untouched.
        let original = manifestBytes()
        let refused = secret("set", yes: false)
        expect(refused.error?.exit == 4 && refused.error?.code == "confirmation_required", "secret without --yes is refused with exit 4")
        expect(refused.error?.message.contains("check with the user first") == true, "the refusal says to check with the user")
        expect(secret("remove", yes: false).error?.exit == 4, "secret remove without --yes is refused too")
        var forged = try ControlRequest.parse(["secret", fixture.id, "set", "BOT_TOKEN"])
        forged.secretValue = values[0]
        expect(!reply(forged).ok, "a wire request carrying a value without --yes is refused")
        var forgedRemove = try ControlRequest.parse(["secret", fixture.id, "remove", "BOT_TOKEN", "--yes"])
        forgedRemove.secretValue = values[0]
        expect(!reply(forgedRemove).ok, "remove never carries a value")
        expect(secret("set", value: nil).error?.exit == 2, "set needs its value")
        expect(secret("set", value: "two\nlines").error?.exit == 2, "a value is one line")
        expect(secret("set", value: values[0], id: "org.example.missing").error?.exit == 6, "an unknown id is not found")
        expect(keychain.items.isEmpty && manifestBytes() == original && defaults.string(forKey: ServicesAppState.trustKey(fixture.id)) == nil,
               "refusals store and change nothing")

        // Set: the value lands in the Keychain only; the manifest lists the name and is a new, untrusted generation.
        state.trustManaged(row().generation)
        expect(state.setControlAllowed(row().generation, allowed: true), "fixture trusted and opted in")
        let stored = secret("set", value: values[0])
        expect(stored.ok && object(stored)["stored"] == .bool(true) && object(stored)["manifestChanged"] == .bool(true), "set stores the secret")
        expect(object(stored)["name"] == .string("BOT_TOKEN") && object(stored)["processAction"] == .string("none"), "set reports the name, never a process action")
        expect(keychain.items[account] == Data(values[0].utf8), "the Keychain holds the value")
        expect(row().manifest.secretEnv == ["BOT_TOKEN"], "the manifest lists the name")
        let manifestText = String(decoding: manifestBytes(), as: UTF8.self)
        expect(manifestText.contains("BOT_TOKEN") && !manifestText.contains(values[0]), "the manifest file holds the name, never the value")
        expect(!row().trusted && !row().controlAllowed && !row().canControl, "a manifest change is untrusted and not opted in, like edit")
        expect(object(stored)["humanStep"] != nil, "set says the new generation needs trust again")

        // Replace: a name the manifest already lists. Only the Keychain changes; trust and the generation stay.
        state.trustManaged(row().generation)
        let generation = row().generation
        let bytes = manifestBytes()
        let replaced = secret("set", value: values[1])
        expect(replaced.ok && object(replaced)["manifestChanged"] == .bool(false) && object(replaced)["humanStep"] == nil, "replace leaves the manifest alone")
        expect(keychain.items[account] == Data(values[1].utf8), "replace stores the new value")
        expect(row().generation == generation && manifestBytes() == bytes && row().trusted, "replace keeps the generation and its trust")

        // A refused Keychain write keeps the previous value.
        keychain.refuse = true
        let failed = secret("set", value: values[2])
        expect(!failed.ok && failed.error?.code == "secret_refused" && failed.error?.exit == 5, "a refused Keychain write fails")
        keychain.refuse = false
        expect(keychain.items[account] == Data(values[1].utf8) && row().generation == generation, "a failed replace keeps the previous value")

        // Remove: the Keychain item and the manifest's name both go.
        let removed = secret("remove")
        expect(removed.ok && object(removed)["stored"] == .bool(false) && object(removed)["manifestChanged"] == .bool(true), "remove drops the secret")
        expect(keychain.items[account] == nil && row().manifest.secretEnv.isEmpty, "remove clears the Keychain item and the manifest name")
        expect(!row().trusted && !row().canControl, "dropping a name is a manifest change too")
        let again = secret("remove")
        expect(again.ok && object(again)["manifestChanged"] == .bool(false), "removing a name that is gone is harmless")

        // A value never appears in any reply, and nothing ran.
        for value in values { expect(!transcript.contains(value), "no reply carries a secret value") }
        queue.sync {}
        expect(actions.isEmpty, "secret commands never start or stop anything")
        state.deleteService(row().generation, stopProcess: false)
    }

    @MainActor
    static func testExternalManifestRefresh() throws {
        let fm = FileManager.default
        ManifestStore.ensureScaffold()
        let id = "org.example.external-refresh"
        let target = URL(fileURLWithPath: Paths.pluginsAvailable).appendingPathComponent("external-refresh.json")
        let link = URL(fileURLWithPath: Paths.pluginsEnabled).appendingPathComponent("external-refresh.json")
        func write(_ name: String) throws {
            let m = ServiceManifest(id: id, name: name, command: "/usr/bin/true", healthcheck: HealthCheck(type: .pidfile))
            try JSONEncoder().encode(m).write(to: target, options: .atomic)
        }
        try write("Before")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        defer { try? fm.removeItem(at: link); try? fm.removeItem(at: target) }
        var actions = 0
        let state = ServicesAppState(defaults: MemoryDefaults(), startService: { _ in actions += 1 }, stopService: { _ in actions += 1 }, monitorsEnabled: false)
        let before = state.managed.first { $0.id == id }!.generation
        try write("After target edit")
        state.refreshStatus()
        expect(state.managed.first { $0.id == id }?.name == "After target edit", "status tick detects symlink target atomic replacement")
        expect(state.managed.first { $0.id == id }?.generation != before, "target replacement refreshes generation and trust")
        let enabled = URL(fileURLWithPath: Paths.pluginsEnabled)
        let old = enabled.deletingLastPathComponent().appendingPathComponent("enabled-old-fixture")
        try fm.moveItem(at: enabled, to: old)
        defer { try? fm.removeItem(at: enabled); try? fm.moveItem(at: old, to: enabled) }
        try fm.createDirectory(at: enabled, withIntermediateDirectories: false)
        state.refreshStatus()
        expect(!state.managed.contains { $0.id == id }, "status tick detects replaced enabled directory")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        state.refreshStatus()
        expect(state.managed.contains { $0.id == id }, "new directory entries appear without restart")
        expect(actions == 0, "filesystem refresh never controls a service")
    }

    /// #20: a poll that sees the same state publishes nothing (no SwiftUI
    /// redraw), probes each due item once and writes no widget file. A real
    /// change still publishes, and #14's hold still keeps one slow probe from
    /// showing Stopped.
    @MainActor
    static func testUnchangedPollPublishesNothing() async throws {
        let fixture = ServiceManifest(id: "org.example.idle-poll", name: "Idle poll", command: "/usr/bin/true",
            healthcheck: HealthCheck(type: .tcp, host: "127.0.0.1", port: 9))
        // Let earlier tests' queued main-thread work (removals) finish first.
        try? await Task.sleep(nanoseconds: 100_000_000)
        try ManifestStore.writeManifest(fixture)
        let up = Services.Observation(running: true, portInUseByOther: false, listener: .attributed)
        let slow = Services.Observation(running: false, portInUseByOther: false,
                                        probeFailure: .timedOut(seconds: 2), listener: .attributed)
        let probe = ScriptedProbe(id: fixture.id, up)
        var actions = 0
        let state = ServicesAppState(defaults: MemoryDefaults(), startService: { _ in actions += 1 },
                                     stopService: { _ in actions += 1 }, monitorsEnabled: false, statusProbe: probe.observe)
        defer {
            if let row = state.managed.first(where: { $0.id == fixture.id }) { state.deleteService(row.generation, stopProcess: false) }
        }
        var publishes = 0
        let sink = state.objectWillChange.sink { _ in publishes += 1 }
        defer { sink.cancel() }
        func row() -> ManagedServiceState { state.managed.first { $0.id == fixture.id }! }
        /// One forced poll, returned once its result has been applied.
        func poll() async {
            let before = state.lastObservedAt(row().generation)
            state.refreshStatus()
            var spins = 0
            while state.lastObservedAt(row().generation) == before && spins < 400 {
                try? await Task.sleep(nanoseconds: 5_000_000)
                spins += 1
            }
            expect(state.lastObservedAt(row().generation) != before, "poll result applied")
        }

        await poll()
        expect(row().running && publishes >= 1 && probe.calls == 1, "first observation shows Running and publishes")
        let widgetWrite = WidgetSharedStore.read()?.updatedAt
        expect(widgetWrite != nil, "the first observation wrote the widget file")
        publishes = 0
        for _ in 0..<5 { await poll() }
        expect(publishes == 0, "5 polls with the same state publish nothing, so no view redraws (got \(publishes))")
        expect(probe.calls == 6, "each poll probes the item exactly once (got \(probe.calls - 1) for 5)")
        expect(WidgetSharedStore.read()?.updatedAt == widgetWrite, "unchanged polls write no widget file")
        expect(row().running, "and the row stays Running")

        // A status tick with nothing due (tcp: 5 s) probes nothing, publishes nothing.
        state.reloadManaged()
        try? await Task.sleep(nanoseconds: 50_000_000)
        expect(probe.calls == 6 && publishes == 0, "a tick with nothing due probes and publishes nothing")

        // #14: one slow probe while the listener is still open is held.
        probe.reply(slow)
        await poll()
        expect(row().running && publishes == 0, "a held miss keeps Running and redraws nothing")
        await poll()
        expect(!row().running && publishes >= 1, "the second miss in a row shows Stopped and publishes")
        publishes = 0
        await poll()
        expect(!row().running && publishes == 0, "Stopped polled again publishes nothing")
        probe.reply(up)
        await poll()
        expect(row().running && publishes >= 1, "recovery shows Running again")
        expect(actions == 0, "polling never starts or stops anything")
    }

    /// #20: one status round over pgrep items reads our user's processes
    /// exactly once. Four items whose patterns match a live child of ours
    /// launch no pgrep (1.3.13 launched one pgrep per item per round); one
    /// item whose pattern matches nothing launches exactly one, the pgrep
    /// fallback. The next round reads the table again. The items are probed
    /// with the production observation; other rows answer Stopped unprobed.
    @MainActor
    static func testProbeRoundSharesOneProcessSnapshot() async throws {
        let digits = String(UInt32.random(in: 100_000_000...999_999_999))
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30.\(digits)"]
        try child.run()
        defer {
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            child.waitUntilExit()
        }
        let matching = ["^/bin/sleep 30\\.\(digits)$", "sleep 30\\.\(digits)", "30\\.\(digits)$", "^/bin/sleep 30\\.\(digits)"]
        let ready = Date().addingTimeInterval(5)
        while (ProcessSnapshot.capture().pids(matching: matching[0]) ?? []).isEmpty && Date() < ready { usleep(20_000) }
        var fixtures = matching.enumerated().map { index, pattern in
            ServiceManifest(id: "org.example.round-\(index)", name: "Round \(index)", command: "/usr/bin/true",
                            healthcheck: HealthCheck(type: .pgrep, patterns: [pattern]))
        }
        let absentID = "org.example.round-absent"
        fixtures.append(ServiceManifest(id: absentID, name: "Round absent", command: "/usr/bin/true",
                                        healthcheck: HealthCheck(type: .pgrep, patterns: ["sh20-round-absent-\(UUID().uuidString)"])))
        try? await Task.sleep(nanoseconds: 100_000_000)
        for fixture in fixtures { try ManifestStore.writeManifest(fixture) }
        let ids = Set(fixtures.map(\.id))
        let state = ServicesAppState(defaults: MemoryDefaults(), startService: { _ in }, stopService: { _ in },
                                     monitorsEnabled: false, statusProbe: { manifest, processes in
            ids.contains(manifest.id) ? Services.observation(manifest, processes: processes)
                : Services.Observation(running: false, portInUseByOther: false)
        })
        defer {
            for row in state.managed where ids.contains(row.id) { state.deleteService(row.generation, stopProcess: false) }
        }
        let rows = state.managed.filter { ids.contains($0.id) }
        expect(rows.count == fixtures.count, "all \(fixtures.count) pgrep fixtures are loaded")
        /// One forced round over every row, returned once it has been applied.
        func round() async {
            let before = rows.map { state.lastObservedAt($0.generation) }
            state.refreshStatus()
            var spins = 0
            while zip(rows, before).contains(where: { state.lastObservedAt($0.0.generation) == $0.1 }) && spins < 400 {
                try? await Task.sleep(nanoseconds: 5_000_000)
                spins += 1
            }
        }
        let snapshotsBefore = ProcessSnapshot.captureCount
        let launchesBefore = BoundedProcessRunner.launchCount
        await round()
        expect(rows.allSatisfy { state.lastObservedAt($0.generation) != nil }, "every pgrep item was probed")
        expect(ProcessSnapshot.captureCount - snapshotsBefore == 1,
               "\(fixtures.count) pgrep items in one round read the process table once (got \(ProcessSnapshot.captureCount - snapshotsBefore))")
        expect(BoundedProcessRunner.launchCount - launchesBefore == 1,
               "only the unmatched pattern launches pgrep, once (got \(BoundedProcessRunner.launchCount - launchesBefore))")
        let shown = state.managed.filter { ids.contains($0.id) }
        expect(shown.filter { $0.id != absentID }.allSatisfy(\.running), "items matching the live child show Running")
        expect(shown.filter { $0.id == absentID }.allSatisfy { !$0.running }, "the absent pattern still shows Stopped")
        await round()
        expect(ProcessSnapshot.captureCount - snapshotsBefore == 2, "the next round reads the table again, never the old snapshot")
        expect(BoundedProcessRunner.launchCount - launchesBefore == 2, "and asks pgrep again for the unmatched pattern only")
    }

    /// #28: favorites, renames, hides and the auto-refresh setting through the
    /// CLI handler; all of them survive a relaunch on the same defaults, and
    /// no manifest file is rewritten, added or removed.
    @MainActor
    static func testFavoritesSettingsAndRelaunch() throws {
        let defaults = MemoryDefaults()
        let fixture = ServiceManifest(id: "org.example.p1-favorite", name: "Favorite fixture", command: "/usr/bin/true",
            healthcheck: HealthCheck(type: .tcp, host: "127.0.0.1", port: 9))
        let written = try ManifestStore.writeManifest(fixture)
        func snapshotFiles() throws -> [String: Data] {
            var files: [String: Data] = [:]
            for directory in [Paths.pluginsAvailable, Paths.pluginsEnabled] {
                for name in try FileManager.default.contentsOfDirectory(atPath: directory) {
                    let path = directory + "/" + name
                    files[path] = (try? Data(contentsOf: URL(fileURLWithPath: path))) ?? Data()
                }
            }
            return files
        }
        let before = try snapshotFiles()
        let state = ServicesAppState(defaults: defaults, monitorsEnabled: false, refreshTimers: StepTimers())
        defer { if let row = state.managed.first(where: { $0.id == fixture.id }) { state.deleteService(row.generation, stopProcess: false) } }
        let tcp = { (address: String, port: Int) in DiscoveredEndpoint(proto: "tcp", address: address, port: port) }
        let items = [
            DiscoveredService(id: "port-8080-python3-12", name: "python3.12", source: "Listening port", classification: .observationOnly,
                              reason: "fixture", group: .web, endpoints: [tcp("*", 8080)], pid: 501, process: "python3.12",
                              pageURL: "http://127.0.0.1:8080/"),
            DiscoveredService(id: "job-org-example-gateway", name: "org.example.gateway", source: "launchd job", classification: .potentiallyImportable,
                              reason: "fixture", group: .bots, pid: 502, process: "python3", launchdLabel: "org.example.gateway"),
        ]
        func reply(_ words: [String], scanned: [DiscoveredService]? = nil) -> ControlEnvelope {
            state.controlReply(try! ControlRequest.parse(words), scanned: scanned)
        }
        func object(_ envelope: ControlEnvelope) -> [String: ControlValue] {
            if case .object(let o)? = envelope.result { return o }
            return [:]
        }
        func scanRow(_ envelope: ControlEnvelope, _ key: String) -> [String: ControlValue] {
            guard case .array(let rows)? = object(envelope)["results"] else { return [:] }
            for case .object(let r) in rows where r["key"] == .string(key) { return r }
            return [:]
        }
        expect(AutoRefresh.allCases.map(\.rawValue) == ControlRequest.autoRefreshValues, "CLI and app agree on auto-refresh values")
        let scan = reply(["scan"], scanned: items)
        expect(scanRow(scan, "port-8080-python3-12")["section"] == .string("dashboards")
               && scanRow(scan, "port-8080-python3-12")["pageURL"] == .string("http://127.0.0.1:8080/"), "scan reports a dashboard and its address")
        expect(scanRow(scan, "job-org-example-gateway")["section"] == .string("gateways"), "scan reports a gateway")
        expect(scanRow(scan, "job-org-example-gateway")["favorite"] == .bool(false), "nothing is a favorite by default")

        expect(reply(["favorite", "port-8080-python3-12"]).ok && reply(["favorite", fixture.id]).ok, "scan rows and list items can be starred")
        expect(reply(["favorite", "port-1-nothing"]).error?.exit == 6, "unknown favorite targets are not found")
        expect(scanRow(reply(["scan"]), "port-8080-python3-12")["favorite"] == .bool(true), "scan reports the star")
        expect(reply(["rename", "port-8080-python3-12", "Open WebUI"]).ok && reply(["hide", "job-org-example-gateway"]).ok, "rename and hide")

        let list = object(reply(["list"]))
        guard case .array(let sections)? = list["sections"], case .object(let first)? = sections.first,
              case .array(let favoriteRows)? = first["rows"] else { expect(false, "list has sections"); return }
        expect(first["section"] == .string("favorites") && favoriteRows.count == 2, "list: Favorites on top with both stars")
        let favoriteNames = favoriteRows.compactMap { row -> String? in
            if case .object(let r) = row, case .string(let name)? = r["name"] { return name }
            return nil
        }
        expect(favoriteNames == ["Favorite fixture", "Open WebUI"], "favorites carry the owner's names (got \(favoriteNames))")
        let sectionNames = sections.compactMap { value -> String? in
            if case .object(let g) = value, case .string(let name)? = g["section"] { return name }
            return nil
        }
        expect(!sectionNames.contains("gateways"), "the hidden gateway is left out of the sections")
        guard case .array(let services)? = list["services"] else { expect(false, "list services"); return }
        let row = services.compactMap { value -> [String: ControlValue]? in
            if case .object(let r) = value, r["id"] == .string(fixture.id) { return r }
            return nil
        }.first
        expect(row?["favorite"] == .bool(true) && row?["section"] == .string("servers"), "list rows carry the star and their section")

        expect(object(reply(["settings"]))["autoRefresh"] == .string("off"), "auto-refresh is off by default")
        expect(object(reply(["settings", "auto-refresh", "15m"]))["autoRefresh"] == .string("15m"), "settings auto-refresh 15m")
        expect(state.autoRefresh == .every15m && defaults.string(forKey: AutoRefresh.defaultsKey) == "15m", "the setting is stored")
        expect(state.refreshCoordinator.autoRefreshScheduled, "and scheduled")

        let refreshed = object(reply(["refresh"], scanned: items))
        expect(refreshed["scanned"] == .bool(true) && refreshed["results"] == .int(2) && refreshed["scannedAt"] != .null, "refresh reports its scan")

        // Relaunch on the same defaults: everything the owner chose is kept.
        let timers = StepTimers()
        let relaunched = ServicesAppState(defaults: defaults, monitorsEnabled: false, refreshTimers: timers)
        let store = relaunched.curation
        expect(store.isFavorite(.scan("port-8080-python3-12")) && store.isFavorite(.item(fixture.id)), "favorites survive a relaunch")
        expect(store.name(.scan("port-8080-python3-12")) == "Open WebUI" && store.isHidden(.scan("job-org-example-gateway")), "renames and hides survive a relaunch")
        expect(relaunched.autoRefresh == .every15m && timers.active.count == 1 && timers.active[0].interval == 900, "auto-refresh survives a relaunch")
        relaunched.autoRefresh = .off
        expect(timers.active.isEmpty && defaults.string(forKey: AutoRefresh.defaultsKey) == "off", "turning it off cancels the timer")
        expect(reply(["unfavorite", fixture.id]).ok && !state.curation.isFavorite(.item(fixture.id)), "unfavorite")

        // #32: a star and a name saved under a pre-#32 port-only key move to
        // the address-bearing key as soon as a scan shows that row.
        let bound = DiscoveredService(id: ServiceDiscoveryScanner.listenerKey(first: tcp("127.0.0.2", 8090), process: "node"),
                                      name: "node", source: "Listening port", classification: .observationOnly, reason: "fixture",
                                      group: .web, endpoints: [tcp("127.0.0.2", 8090)], pid: 503, process: "node")
        state.curation.setFavorite(.scan("port-8090-node"), true)
        state.curation.rename(.scan("port-8090-node"), to: "Old name")
        let migrated = scanRow(reply(["scan"], scanned: items + [bound]), bound.id)
        expect(bound.id == "port-8090-127-0-0-2-node", "a listener bound to one address keys by address and port (got \(bound.id))")
        expect(migrated["favorite"] == .bool(true) && migrated["name"] == .string("Old name"), "port-only curation is migrated on read")
        expect(!state.curation.isFavorite(.scan("port-8090-node")) && state.curation.name(.scan("port-8090-node")) == nil,
               "the port-only key is gone after the move")

        let after = try snapshotFiles()
        expect(after == before, "favorites, renames, hides and settings never touch a manifest file")
        expect(after[written.sourcePath] == before[written.sourcePath], "the fixture manifest is byte-identical")
    }

    /// #28: closed and auto-refresh off, the app does nothing: no timer, no
    /// scan, no status probe, no helper process. Opening shows the last scan
    /// at once and runs exactly one background scan plus one status pass.
    @MainActor
    static func testRefreshOnOpenAndIdle() async throws {
        let fixture = ServiceManifest(id: "org.example.p1-idle", name: "Idle fixture", command: "/usr/bin/true",
            healthcheck: HealthCheck(type: .tcp, host: "127.0.0.1", port: 9))
        try? await Task.sleep(nanoseconds: 100_000_000)
        try ManifestStore.writeManifest(fixture)
        let up = Services.Observation(running: true, portInUseByOther: false, listener: .attributed)
        let probe = ScriptedProbe(id: fixture.id, up)
        let timers = StepTimers()
        let runner = CountingRunner()
        let launchesBefore = BoundedProcessRunner.launchCount
        let capturesBefore = ProcessSnapshot.captureCount
        let state = ServicesAppState(defaults: MemoryDefaults(), startService: { _ in }, stopService: { _ in },
                                     monitorsEnabled: false, statusProbe: probe.observe, refreshTimers: timers)
        defer { if let row = state.managed.first(where: { $0.id == fixture.id }) { state.deleteService(row.generation, stopProcess: false) } }
        var scanner = ServiceDiscoveryScanner(runner: runner, launchAgentNames: { [] }, inspector: NoInspector())
        scanner.pageProbeTimeout = 0.1
        scanner.pageProbe = { target, _ in target.port == 8080 }
        state.discoveryScanner = scanner

        expect(timers.handles.isEmpty, "closed with auto-refresh off: no timer is scheduled")
        timers.advance(by: 3600)
        state.reloadManaged() // a manifest change while closed
        try? await Task.sleep(nanoseconds: 200_000_000)
        expect(runner.calls == 0 && probe.calls == 0, "an idle hour and a reload: no scan, no status probe")
        expect(BoundedProcessRunner.launchCount == launchesBefore && ProcessSnapshot.captureCount == capturesBefore,
               "no helper process and no process-table read while idle")

        let cached = [DiscoveredService(id: "port-9999-old", name: "old", source: "Listening port", classification: .observationOnly,
                                        reason: "fixture", endpoints: [DiscoveredEndpoint(proto: "tcp", address: "127.0.0.1", port: 9999)])]
        state.applyScan(cached, at: Date(timeIntervalSinceNow: -3600))
        state.surfaceOpened(.popover)
        expect(state.discoveryResults == cached && state.discoveryInProgress, "open shows the last results at once; the scan runs in the background")
        expect(timers.active.count == 1 && timers.active[0].interval == HealthProbeSchedule.tick, "the status tick runs while open")
        var spins = 0
        while (state.discoveryInProgress || probe.calls == 0) && spins < 500 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            spins += 1
        }
        expect(!state.discoveryInProgress && runner.calls == 3, "exactly one scan: lsof TCP, lsof UDP, launchctl list (got \(runner.calls))")
        expect(probe.calls == 1, "and one status pass (got \(probe.calls))")
        let web = state.discoveryResults.first { $0.id == "port-8080-python3-12" }
        expect(web?.section == .dashboards && web?.pageURL == "http://127.0.0.1:8080/", "the page check makes the port a dashboard")
        expect(state.discoveryResults.first { $0.id == "job-org-example-backup" }?.section == .jobs, "a job without a port is a background job")
        expect(!state.discoveryResults.contains { $0.id == "port-9999-old" } && state.lastScanAt != nil, "the new scan replaced the cached one")
        let groups = state.automaticGroups.map { $0.section?.rawValue ?? "favorites" }
        expect(groups.first == "dashboards" && groups.contains("jobs") && groups.contains("servers"), "the automatic view is sectioned (got \(groups))")

        state.surfaceOpened(.window)
        try? await Task.sleep(nanoseconds: 100_000_000)
        expect(runner.calls == 3, "opening again right after reuses that scan")
        state.surfaceClosed(.popover)
        state.surfaceClosed(.window)
        expect(timers.active.isEmpty, "closing both cancels the tick")
        let calls = runner.calls, probes = probe.calls
        timers.advance(by: 3600)
        try? await Task.sleep(nanoseconds: 200_000_000)
        expect(runner.calls == calls && probe.calls == probes, "closed again: idle")
        expect(BoundedProcessRunner.launchCount == launchesBefore, "the fixture scan launched no real helper")
    }

    /// Review pass 1, finding 2: a favorite follows the row that is shown. A
    /// star on a scan row moves to the item Add from scan makes; favorite and
    /// unfavorite through the old scan key reach that item; all of it survives
    /// a relaunch and never rewrites a manifest.
    @MainActor
    static func testFavoritesAcrossAddFromScan() throws {
        let defaults = MemoryDefaults()
        let state = ServicesAppState(defaults: defaults, monitorsEnabled: false, refreshTimers: StepTimers())
        let tcp = { (address: String, port: Int) in DiscoveredEndpoint(proto: "tcp", address: address, port: port) }
        let first = DiscoveredService(id: "port-8081-fav-one", name: "fav-one", source: "Listening port", classification: .observationOnly,
                                      reason: "fixture", group: .web, endpoints: [tcp("127.0.0.1", 8081)], pid: 601, process: "fav-one")
        let second = DiscoveredService(id: "port-8082-fav-two", name: "fav-two", source: "Listening port", classification: .observationOnly,
                                       reason: "fixture", group: .web, endpoints: [tcp("127.0.0.1", 8082)], pid: 602, process: "fav-two")
        state.applyScan([first, second])
        func reply(_ words: [String]) -> ControlEnvelope { state.controlReply(try! ControlRequest.parse(words)) }
        func entry(_ ref: AutomaticEntry.Ref) -> AutomaticEntry? { state.automaticEntries.first { $0.ref == ref } }
        func manifestBytes() -> [String: Data] {
            var files: [String: Data] = [:]
            for directory in [Paths.pluginsAvailable, Paths.pluginsEnabled] {
                for name in (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [] {
                    let path = directory + "/" + name
                    files[path] = (try? Data(contentsOf: URL(fileURLWithPath: path))) ?? Data()
                }
            }
            return files
        }
        defer {
            for id in ["scan." + first.id, "scan." + second.id] {
                if let row = state.managed.first(where: { $0.id == id }) { state.deleteService(row.generation, stopProcess: false) }
            }
        }
        let beforeAdd = manifestBytes()

        // Starred scan row → Add from scan: the item that replaces it is starred.
        expect(reply(["favorite", first.id]).ok && entry(.scan(first.id))?.favorite == true, "a starred scan row shows in Favorites")
        expect(reply(["add", "--scan", first.id]).ok, "the starred row is added")
        let firstItem = "scan." + first.id
        expect(entry(.scan(first.id)) == nil, "the scan row is replaced by its item")
        expect(entry(.item(firstItem))?.favorite == true, "the item that replaced it is a favorite")
        expect(state.curation.isFavorite(.item(firstItem)) && !state.curation.isFavorite(.scan(first.id)), "the star moved: stored once, on the item")
        let addedBytes = manifestBytes()
        // Manifest files are named by `fileStem` (id + short hash), not the bare id.
        let firstBytes = addedBytes[addedBytes.keys.first { $0.hasSuffix("/" + ManifestStore.fileStem(firstItem) + ".json") } ?? ""]
        expect(firstBytes != nil, "the added manifest was written")
        expect(beforeAdd.allSatisfy { addedBytes[$0.key] == $0.value }, "Add from scan changed no existing manifest")

        // Through the old scan key, both directions, reaching the displayed item.
        expect(reply(["unfavorite", first.id]).ok, "unfavorite through the replaced scan key is accepted")
        expect(entry(.item(firstItem))?.favorite == false, "…and unstars the displayed item")
        expect(!state.curation.isFavorite(.scan(first.id)) && !state.curation.isFavorite(.item(firstItem)), "…leaving nothing stored")
        expect(reply(["favorite", first.id]).ok && entry(.item(firstItem))?.favorite == true, "favorite through the replaced scan key stars the displayed item")
        expect(!state.curation.isFavorite(.scan(first.id)), "…without storing a hidden duplicate on the suppressed row")
        expect(reply(["unfavorite", firstItem]).ok && entry(.item(firstItem))?.favorite == false, "unfavorite by the item id works too")

        // An unstarred row is added, then starred and unstarred only by its old key.
        expect(reply(["add", "--scan", second.id]).ok, "an unstarred row is added")
        let secondItem = "scan." + second.id
        expect(entry(.item(secondItem))?.favorite == false, "adding does not invent a star")
        expect(reply(["favorite", second.id]).ok && entry(.item(secondItem))?.favorite == true, "favorite <old scan key> stars the displayed item")
        expect(reply(["favorite", secondItem]).ok && entry(.item(secondItem))?.favorite == true, "starring the item id as well changes nothing")
        // A star left on the suppressed row by an older build still shows on the item and unstars with it.
        state.curation.setFavorite(.item(secondItem), false)
        state.curation.setFavorite(.scan(second.id), true)
        expect(entry(.item(secondItem))?.favorite == true, "a leftover star on the replaced row is read as the item's")
        expect(reply(["unfavorite", secondItem]).ok && entry(.item(secondItem))?.favorite == false && !state.curation.isFavorite(.scan(second.id)),
               "unfavorite by item id clears the leftover too")

        // Keep one star of each kind, relaunch on the same defaults.
        expect(reply(["favorite", first.id]).ok && reply(["favorite", secondItem]).ok, "both items starred")
        let beforeRelaunch = manifestBytes()
        let relaunched = ServicesAppState(defaults: defaults, monitorsEnabled: false, refreshTimers: StepTimers())
        relaunched.applyScan([first, second])
        let relaunchedEntries = relaunched.automaticEntries
        expect(relaunchedEntries.first { $0.ref == .item(firstItem) }?.favorite == true
               && relaunchedEntries.first { $0.ref == .item(secondItem) }?.favorite == true, "both favorites survive a relaunch on the displayed items")
        expect(!relaunchedEntries.contains { $0.ref == .scan(first.id) || $0.ref == .scan(second.id) }, "the replaced scan rows stay replaced after a relaunch")
        relaunched.setFavorite(.scan(first.id), false)
        expect(relaunched.automaticEntries.first { $0.ref == .item(firstItem) }?.favorite == false, "unfavorite through the old key works after a relaunch")
        relaunched.setFavorite(.scan(first.id), true)
        expect(relaunched.curation.isFavorite(.item(firstItem)), "…and favorite too")

        let after = manifestBytes()
        expect(beforeRelaunch == after, "favorites, aliases and relaunch never rewrite a manifest (byte-compared)")
        expect(after[after.keys.first { $0.hasSuffix("/" + ManifestStore.fileStem(firstItem) + ".json") } ?? ""] == firstBytes, "the added manifest is byte-identical after every star change")
    }

    /// #28 phase 2: manual mode, picks and folders through the CLI handler.
    /// A mode switch keeps both lists, a non-empty folder is never deleted,
    /// Add from scan keeps a pick (and its folder) on the new item, all of
    /// it survives a relaunch, a foreign list file is refused and left
    /// byte-identical, and no existing manifest is ever rewritten.
    @MainActor
    static func testManualModeAndFolders() throws {
        try? FileManager.default.removeItem(atPath: Paths.myListFile)
        defer { try? FileManager.default.removeItem(atPath: Paths.myListFile) }
        let defaults = MemoryDefaults()
        let fixture = ServiceManifest(id: "org.example.p2-gateway", name: "Gateway fixture", command: "/usr/bin/true",
            healthcheck: HealthCheck(type: .tcp, host: "127.0.0.1", port: 9))
        try ManifestStore.writeManifest(fixture)
        let state = ServicesAppState(defaults: defaults, monitorsEnabled: false, refreshTimers: StepTimers())
        let tcp = { (address: String, port: Int) in DiscoveredEndpoint(proto: "tcp", address: address, port: port) }
        let dashboard = DiscoveredService(id: "port-8085-p2-dash", name: "p2-dash", source: "Listening port", classification: .observationOnly,
                                          reason: "fixture", group: .web, endpoints: [tcp("127.0.0.1", 8085)], pid: 701, process: "p2-dash",
                                          pageURL: "http://127.0.0.1:8085/")
        let api = DiscoveredService(id: "port-8086-p2-api", name: "p2-api", source: "Listening port", classification: .observationOnly,
                                    reason: "fixture", group: .web, endpoints: [tcp("127.0.0.1", 8086)], pid: 702, process: "p2-api")
        let apiItem = "scan." + api.id
        defer {
            for id in [fixture.id, apiItem] {
                if let row = state.managed.first(where: { $0.id == id }) { state.deleteService(row.generation, stopProcess: false) }
            }
        }
        func reply(_ words: [String], scanned: [DiscoveredService]? = nil) -> ControlEnvelope {
            state.controlReply(try! ControlRequest.parse(words), scanned: scanned)
        }
        func object(_ envelope: ControlEnvelope) -> [String: ControlValue] {
            if case .object(let o)? = envelope.result { return o }
            return [:]
        }
        func myList() -> [String: ControlValue] {
            if case .object(let o)? = object(reply(["list"]))["myList"] { return o }
            return [:]
        }
        func groups() -> [[String: ControlValue]] {
            guard case .array(let values)? = myList()["sections"] else { return [] }
            return values.compactMap { if case .object(let g) = $0 { return g } else { return nil } }
        }
        func names(_ group: [String: ControlValue]?) -> [String] {
            guard case .array(let rows)? = group?["rows"] else { return [] }
            return rows.compactMap { row in
                if case .object(let r) = row, case .string(let name)? = r["name"] { return name }
                return nil
            }
        }
        func picked(_ key: String) -> ControlValue? {
            guard case .array(let rows)? = object(reply(["scan", "--all"]))["results"] else { return nil }
            for case .object(let r) in rows where r["key"] == .string(key) { return r["picked"] }
            return nil
        }
        func manifestBytes() -> [String: Data] {
            var files: [String: Data] = [:]
            for directory in [Paths.pluginsAvailable, Paths.pluginsEnabled] {
                for name in (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [] {
                    let path = directory + "/" + name
                    files[path] = (try? Data(contentsOf: URL(fileURLWithPath: path))) ?? Data()
                }
            }
            return files
        }
        let before = manifestBytes()
        _ = reply(["scan"], scanned: [dashboard, api])

        // Automatic by default; reading the mode writes nothing.
        let read = object(reply(["mode"]))
        expect(read["mode"] == .string("automatic") && read["listFile"] == .string("absent"), "automatic by default, no list file yet")
        expect(!FileManager.default.fileExists(atPath: Paths.myListFile), "reading the mode writes nothing")

        // Manual: the existing items become picks.
        let manual = object(reply(["mode", "manual"]))
        expect(manual["mode"] == .string("manual") && manual["listFile"] == .string("ok")
               && manual["picks"] == .int(state.managed.count), "mode manual writes the list with today's items (got \(manual))")
        expect(state.viewMode == .manual && !state.displayedGroups.flatMap(\.entries).contains { $0.ref == .scan(dashboard.id) },
               "manual shows only picks: the unpicked scan row is gone")

        // pick, folders, move, delete-non-empty refused.
        expect(object(reply(["pick", dashboard.id]))["added"] == .bool(true) && picked(dashboard.id) == .bool(true), "pick a scan row; scan reports it")
        expect(picked(api.id) == .bool(false), "an unpicked row reports picked false")
        expect(reply(["pick", "port-1-nothing"]).error?.exit == 6, "unknown pick target: not found")
        expect(reply(["folder", "create", "TOOLS"]).ok, "folder create")
        expect(reply(["folder", "create", "tools"]).error?.code == "folder_exists", "folder names are unique without regard to case")
        expect(reply(["move", dashboard.id, "TOOLS"]).ok && reply(["move", fixture.id, "TOOLS"]).ok, "move a scan row and an item into the folder")
        let beforeDelete = try Data(contentsOf: URL(fileURLWithPath: Paths.myListFile))
        expect(reply(["folder", "delete", "TOOLS"]).error?.code == "folder_not_empty", "a non-empty folder is never deleted")
        expect((try? Data(contentsOf: URL(fileURLWithPath: Paths.myListFile))) == beforeDelete, "the refused delete wrote nothing")
        let tools = groups().first { $0["folder"] == .string("TOOLS") }
        expect(tools?["section"] == .string("folder") && names(tools) == ["Gateway fixture", "p2-dash"], "list: the folder holds both (got \(groups()))")
        // "Gateway fixture" matches no scan row: its own name puts it in Gateways & bots.
        expect(reply(["move", fixture.id, "auto"]).ok && groups().contains { $0["section"] == .string("gateways") && names($0) == ["Gateway fixture"] },
               "move <id> auto: back to its automatic section (got \(groups()))")

        // Add from scan keeps the pick and its folder on the new item.
        expect(reply(["pick", api.id]).ok && reply(["move", api.id, "TOOLS"]).ok, "pick and file the API row")
        expect(reply(["add", "--scan", api.id]).ok, "add the picked row as an item")
        expect(state.myList.isPicked(.item(apiItem)) && !state.myList.isPicked(.scan(api.id))
               && state.myList.picks.first { $0.ref == "item:" + apiItem }?.folder == "TOOLS", "the pick and its folder moved to the item")
        expect(reply(["move", api.id, "auto"]).ok && reply(["move", apiItem, "TOOLS"]).ok, "the old scan key and the item id both reach it")

        // Mode switch keeps both lists; relaunch keeps everything.
        let kept = state.myList
        expect(reply(["mode", "automatic"]).ok && state.myList.folders == kept.folders && state.myList.picks == kept.picks,
               "switching to automatic keeps folders and picks")
        expect(state.displayedGroups == state.automaticGroups, "automatic shows the automatic view")
        expect(reply(["mode", "manual"]).ok, "and back to manual")
        let relaunched = ServicesAppState(defaults: defaults, monitorsEnabled: false, refreshTimers: StepTimers())
        expect(relaunched.myList == state.myList && relaunched.viewMode == .manual, "relaunch reads the same list and mode")

        // Review pass 1, finding 2: the old scan key still reaches the item
        // when its row left the scan, and after a relaunch before any scan.
        state.discoveryResults = []
        expect(reply(["move", api.id, "auto"]).ok && state.myList.picks.first { $0.ref == "item:" + apiItem }?.folder == nil
               && reply(["move", api.id, "TOOLS"]).ok, "the old scan key moves the item with the row absent from the scan")
        let relaunchedNoScan = ServicesAppState(defaults: defaults, monitorsEnabled: false, refreshTimers: StepTimers())
        expect(relaunchedNoScan.discoveryResults.isEmpty && relaunchedNoScan.pickTarget(api.id) == .item(apiItem),
               "after a relaunch, before any scan, the old key names the item")
        let moved = relaunchedNoScan.controlReply(try! ControlRequest.parse(["move", api.id, "auto"]), scanned: nil)
        expect(moved.ok && relaunchedNoScan.myList.picks.first { $0.ref == "item:" + apiItem }?.folder == nil,
               "after a relaunch the old key moves the item")
        expect(relaunchedNoScan.controlReply(try! ControlRequest.parse(["unpick", api.id]), scanned: nil).ok
               && !relaunchedNoScan.myList.isPicked(.item(apiItem)), "after a relaunch the old key unpicks the item")
        expect(relaunchedNoScan.pickTarget(api.id) == .item(apiItem), "an enabled item is still reached by its old key once unpicked")
        // Put the item back through the same app, so the file stays the one `state` reads.
        func relaunchedReply(_ words: [String]) -> ControlEnvelope {
            relaunchedNoScan.controlReply(try! ControlRequest.parse(words), scanned: nil)
        }
        expect(relaunchedReply(["pick", apiItem]).ok && relaunchedReply(["move", apiItem, "TOOLS"]).ok, "put the item back for the checks below")

        // #37: the item switched off (its enabled link removed, the source
        // kept) while its program still listens. The old scan key still
        // moves and unpicks the kept pick (CLI), the row's own menu does the
        // same (app), both through the same move/unpick checks.
        func folderOfItem() -> String?? { state.myList.picks.first { $0.ref == "item:" + apiItem }.map(\.folder) }
        let apiLink = Paths.pluginsEnabled + "/" + ManifestStore.fileStem(apiItem) + ".json"
        let apiSource = Paths.pluginsAvailable + "/" + ManifestStore.fileStem(apiItem) + ".json"
        expect(FileManager.default.fileExists(atPath: apiSource), "the item's source file is in services-available")
        try FileManager.default.removeItem(atPath: apiLink)
        state.loadMyList()
        state.reloadManaged()
        _ = reply(["scan"], scanned: [dashboard, api])
        expect(!state.managed.contains { $0.id == apiItem } && state.discoveryResults.contains { $0.id == api.id }
               && state.myList.isPicked(.item(apiItem)), "switched off, its row still in the scan, its pick kept")
        expect(state.pickTarget(api.id) == .item(apiItem), "the old key names the kept pick, not the bare scan row")
        expect(state.pickTarget(dashboard.id) == .scan(dashboard.id), "an ordinary scan pick still names its scan row")
        expect(reply(["move", api.id, "auto"]).ok && folderOfItem() == .some(nil), "CLI: the old key unfiles the kept pick")
        expect(reply(["move", api.id, "TOOLS"]).ok && folderOfItem() == .some("TOOLS"), "CLI: the old key files it again")
        let beforeRefused = try Data(contentsOf: URL(fileURLWithPath: Paths.myListFile))
        expect(reply(["move", api.id, "Nope"]).error?.exit == 6
               && (try? Data(contentsOf: URL(fileURLWithPath: Paths.myListFile))) == beforeRefused, "CLI: an unknown folder is refused, nothing written")
        let row = state.manualEntries.first { $0.entry.ref == .item(apiItem) }
        expect(row?.entry.missing == true, "the kept pick shows as its own row in the manual view")
        let appTarget = CurationTarget.item(apiItem)   // what the row's … menu passes
        try state.move(appTarget, to: nil)
        expect(folderOfItem() == .some(nil), "app: the row's menu unfiles the kept pick")
        do { try state.move(appTarget, to: "Nope"); expect(false, "app: an unknown folder is refused") }
        catch { expect(error as? MyListError == .noSuchFolder, "app: an unknown folder is refused like the CLI") }
        try state.move(appTarget, to: "TOOLS")
        expect(reply(["unpick", api.id]).ok && !state.myList.isPicked(.item(apiItem)), "CLI: the old key unpicks the kept pick")
        expect(reply(["unpick", api.id]).error?.exit == 6, "then the old key is not picked")
        // The app's remove: picked back by the model, removed from the row.
        _ = try state.changeMyList { (list: inout MyList) throws -> Bool in try list.pick(.item(apiItem), folder: "TOOLS") }
        try state.unpick(appTarget)
        expect(!state.myList.isPicked(.item(apiItem)), "app: the row's Remove from my list unpicks the kept pick")
        // Switched back on: put it back for the checks below.
        try ManifestStore.enableManifest(at: apiSource)
        expect(reply(["pick", apiItem]).ok && reply(["move", apiItem, "TOOLS"]).ok && state.managed.contains { $0.id == apiItem },
               "switched on again and picked back")

        // unpick.
        expect(reply(["unpick", dashboard.id]).ok && reply(["unpick", dashboard.id]).error?.exit == 6, "unpick, then not found")

        // A foreign list file is refused and never overwritten.
        let foreign = Data("{\"schema\":\"services-hub-my-list/9\"}".utf8)
        try foreign.write(to: URL(fileURLWithPath: Paths.myListFile))
        expect(reply(["mode", "manual"]).error?.code == "my_list_refused", "a foreign list file is refused")
        expect(reply(["folder", "create", "X"]).error?.code == "my_list_refused", "every change is refused")
        expect((try? Data(contentsOf: URL(fileURLWithPath: Paths.myListFile))) == foreign, "the foreign file is left byte-identical")
        expect(state.viewMode == .automatic && myList()["listFile"] == .string("refused"), "the app shows automatic and says why")

        let after = manifestBytes()
        expect(before.allSatisfy { after[$0.key] == $0.value }, "no existing manifest was rewritten or removed")
    }

    /// #28 phase 2, review pass 1 finding 3: "Add from file…" (`enableFromFile`)
    /// keeps its enable-only safety (no trust, no control) and joins the
    /// manual list in Manual only; a failed add picks nothing.
    @MainActor
    static func testAddFromFileJoinsManualList() throws {
        try? FileManager.default.removeItem(atPath: Paths.myListFile)
        defer { try? FileManager.default.removeItem(atPath: Paths.myListFile) }
        let defaults = MemoryDefaults()
        let state = ServicesAppState(defaults: defaults, monitorsEnabled: false, refreshTimers: StepTimers())
        let ids = ["org.example.p2-file-auto", "org.example.p2-file-manual", "org.example.p2-file-bad"]
        defer {
            for id in ids {
                if let row = state.managed.first(where: { $0.id == id }) { state.deleteService(row.generation, stopProcess: false) }
                try? FileManager.default.removeItem(atPath: Paths.home + "/" + id + ".json")
            }
        }
        func source(_ id: String) throws -> String {
            let manifest = ServiceManifest(id: id, name: id, command: "/usr/bin/true",
                                           healthcheck: HealthCheck(type: .tcp, host: "127.0.0.1", port: 9))
            let path = Paths.home + "/" + id + ".json"
            try JSONEncoder().encode(manifest).write(to: URL(fileURLWithPath: path))
            return path
        }

        // Automatic: enabled, never picked, no list file written.
        try state.enableFromFile(at: source(ids[0]))
        expect(state.managed.contains { $0.id == ids[0] }, "Add from file enables the manifest")
        expect(defaults.object(forKey: ServicesAppState.trustKey(ids[0])) == nil
               && defaults.object(forKey: ServicesAppState.controlKey(ids[0])) == nil, "Add from file grants neither trust nor control")
        expect(!state.myList.isPicked(.item(ids[0])) && !FileManager.default.fileExists(atPath: Paths.myListFile),
               "in Automatic, Add from file picks nothing and writes no list")

        // Manual: the new service is picked and shown.
        try state.setViewMode(.manual)
        try state.enableFromFile(at: source(ids[1]))
        expect(state.myList.isPicked(.item(ids[1])), "in Manual, Add from file picks the new service")
        expect(state.manualEntries.contains { $0.entry.ref == .item(ids[1]) && !$0.entry.missing }, "…and it shows in the manual view")
        expect(defaults.object(forKey: ServicesAppState.trustKey(ids[1])) == nil, "…still untrusted")

        // A failed add (not a manifest; a missing file) picks nothing.
        let picks = state.myList.picks
        let junk = Paths.home + "/" + ids[2] + ".json"
        try Data("not a manifest".utf8).write(to: URL(fileURLWithPath: junk))
        expect((try? state.enableFromFile(at: junk)) == nil, "a file that is not a manifest is refused")
        expect((try? state.enableFromFile(at: Paths.home + "/p2-file-missing.json")) == nil, "a missing file is refused")
        expect(state.myList.picks == picks && !state.myList.picks.contains { $0.ref.contains("p2-file-bad") }, "a failed add picks nothing in Manual")
    }

    /// Review pass 1, finding 3: with popover and window closed and
    /// auto-refresh off, a wanted supervised item and an unrelated
    /// observe-only item cause no timer, scan, status probe or respawn.
    @MainActor
    static func testClosedIdleWithWantedSupervisedAndObserveOnly() async throws {
        let supervised = ServiceManifest(id: "org.example.p1-wanted", name: "Wanted supervised", command: "/usr/bin/true",
            mode: .supervised, restart: "always", healthcheck: HealthCheck(type: .tcp, host: "127.0.0.1", port: 9))
        let observer = ServiceManifest(id: "org.example.p1-observe", name: "Observe only", command: "",
            observe: ObserveOnly(process: "p1-idle-observe"), mode: .cooperative, healthcheck: HealthCheck(type: .tcp, host: "127.0.0.1", port: 10))
        try? await Task.sleep(nanoseconds: 100_000_000)
        try ManifestStore.writeManifest(supervised)
        try ManifestStore.writeManifest(observer)
        let defaults = MemoryDefaults()
        let probe = CountingProbe()
        let timers = StepTimers()
        let runner = CountingRunner()
        let launchesBefore = BoundedProcessRunner.launchCount
        let capturesBefore = ProcessSnapshot.captureCount
        var started: [String] = []
        let state = ServicesAppState(defaults: defaults, startService: { started.append($0.id) }, stopService: { _ in },
                                     monitorsEnabled: false, statusProbe: probe.observe, refreshTimers: timers)
        defer {
            for id in [supervised.id, observer.id] {
                if let row = state.managed.first(where: { $0.id == id }) { state.deleteService(row.generation, stopProcess: false) }
            }
        }
        var scanner = ServiceDiscoveryScanner(runner: runner, launchAgentNames: { [] }, inspector: NoInspector())
        scanner.pageProbeTimeout = 0.1
        state.discoveryScanner = scanner

        // The supervised item is trusted, opted in and wanted on.
        let generation = state.managed.first { $0.id == supervised.id }!.generation
        state.trustManaged(generation)
        expect(state.setControlAllowed(generation, allowed: true), "the supervised fixture is trusted and opted in")
        defaults.set(true, forKey: ServicesAppState.manifestWantedKey(supervised.id))
        state.reloadManaged()
        let wanted = state.managed.first { $0.id == supervised.id }
        expect(wanted?.wanted == true && wanted?.canControl == true && wanted?.mode == .supervised, "precondition: wanted, controllable, supervised, restart always")
        expect(state.managed.contains { $0.id == observer.id && !$0.canControl }, "precondition: an unrelated observe-only item is in the list")
        expect(state.autoRefresh == .off, "precondition: auto-refresh is off")

        // Closed, auto-refresh off: a minute (the reported 30 ticks) and an hour of nothing.
        expect(timers.handles.isEmpty, "closed: no timer is scheduled for the wanted supervised item")
        timers.advance(by: 60)
        expect(probe.calls(supervised.id) == 0 && probe.calls(observer.id) == 0 && runner.calls == 0,
               "a minute closed: no status tick, no probe of either item, no scan")
        timers.advance(by: 3600)
        state.reloadManaged()
        try? await Task.sleep(nanoseconds: 300_000_000)
        expect(timers.handles.isEmpty && probe.calls(supervised.id) == 0 && probe.calls(observer.id) == 0 && runner.calls == 0,
               "an hour closed: still no timer, probe or scan")
        expect(started.isEmpty, "closed: nothing is respawned or started")
        expect(BoundedProcessRunner.launchCount == launchesBefore && ProcessSnapshot.captureCount == capturesBefore,
               "no helper process and no process-table read while idle")
        expect(state.managed.first { $0.id == supervised.id }?.wanted == true, "the persisted intent is kept")

        // Opening runs one status pass over both items and starts the tick; closing stops it again.
        state.surfaceOpened(.popover)
        var spins = 0
        while (state.discoveryInProgress || probe.calls(supervised.id) == 0 || probe.calls(observer.id) == 0) && spins < 500 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            spins += 1
        }
        expect(probe.calls(supervised.id) >= 1 && probe.calls(observer.id) >= 1, "opening checks every item once")
        expect(timers.active.count == 1 && timers.active[0].interval == HealthProbeSchedule.tick, "the tick runs while open")
        state.surfaceClosed(.popover)
        expect(timers.active.isEmpty, "closing cancels the tick")
        try? await Task.sleep(nanoseconds: 300_000_000)
        let supervisedCalls = probe.calls(supervised.id), observeCalls = probe.calls(observer.id), scans = runner.calls, startedCount = started.count
        timers.advance(by: 3600)
        try? await Task.sleep(nanoseconds: 300_000_000)
        expect(probe.calls(supervised.id) == supervisedCalls && probe.calls(observer.id) == observeCalls && runner.calls == scans && started.count == startedCount,
               "closed again: idle, wanted supervised and observe-only alike")
    }

    /// #28 phase 3: a paired machine is asked with every scan of this Mac
    /// (open, Refresh), is its own group with the usual sections, shows as
    /// unreachable with its last-seen time (never an empty or stale list), and
    /// no `machine` reply ever carries its token. A fixture state never reads
    /// the live machines file.
    @MainActor
    static func testPairedMachines() async throws {
        let state = ServicesAppState(defaults: MemoryDefaults(), monitorsEnabled: false, refreshTimers: StepTimers())
        expect(state.machineStore == nil && state.remoteMachines.isEmpty, "fixture states never read machines.json")
        let directory = Paths.home + "/paired-machines-test"
        defer { try? FileManager.default.removeItem(atPath: directory) }
        state.machineStore = MachineStore(directory: directory)
        state.discoveryScanner = ServiceDiscoveryScanner(runner: CountingRunner(), launchAgentNames: { [] }, inspector: NoInspector())
        let lock = NSLock()
        var answer = RemoteFetchOutcome.unreachable
        var asked = 0
        state.fetchMachine = { _, _ in lock.lock(); defer { lock.unlock() }; asked += 1; return answer }
        func askedCount() -> Int { lock.lock(); defer { lock.unlock() }; return asked }
        func settle(_ count: Int) async {
            var spins = 0
            while (askedCount() < count || state.machineFetchInFlight || state.discoveryInProgress) && spins < 500 {
                try? await Task.sleep(nanoseconds: 10_000_000)
                spins += 1
            }
        }

        let token = "shp_" + String(repeating: "ab", count: 32)
        do { _ = try ControlRequest.parse(["machine", "add", "Build box", "100.64.0.12", "--token-stdin"]); expect(false, "add without --yes accepted") }
        catch let error as ControlFailure { expect(error.exit == 4 && error.code == "confirmation_required", "add without --yes is refused (exit 4)") }
        var add = try ControlRequest.parse(["machine", "add", "Build box", "100.64.0.12", "--yes", "--token-stdin"])
        expect(!state.controlReply(add).ok, "an add without its token is refused")
        add.token = token
        let added = state.controlReply(add)
        expect(added.ok && state.remoteMachines.map(\.machine.id) == ["build-box"], "machine add stores it")
        await settle(1)
        expect(state.remoteMachines.first?.status == .unreachable && state.remoteMachines.first?.lastSeen == nil,
               "asked at once; unreachable, never seen")
        expect(state.remoteMachines.first?.groups.isEmpty == true, "an unreachable machine has no rows")

        let rows = [DiscoveredService(id: "port-8080-python3", name: "python3", source: "Listening port", classification: .observationOnly,
                                      reason: "r", endpoints: [DiscoveredEndpoint(proto: "tcp", address: "*", port: 8080)],
                                      pageURL: "http://127.0.0.1:8080/"),
                    DiscoveredService(id: "job-backup", name: "backup", source: "systemd user unit", classification: .observationOnly,
                                      reason: "r", launchdLabel: "backup.service")]
        lock.lock()
        answer = .scanned(PeerScanResponse(schema: PeerScan.schema, platform: "linux", scannedAt: "2026-11-16T10:00:00Z", results: rows))
        lock.unlock()
        state.refreshNow()
        await settle(2)
        let seen = state.remoteMachines.first?.lastSeen
        expect(state.remoteMachines.first?.status == .reachable && seen != nil, "Refresh asks the machine again")
        expect(state.remoteMachines.first?.groups.map(\.section) == [.dashboards, .jobs], "its own sections")
        expect(state.remoteMachines.first?.groups.first?.entries.first?.pageURL == "http://100.64.0.12:8080/",
               "a wildcard dashboard opens at the machine's address")

        let list = state.controlReply(try ControlRequest.parse(["machine", "list"]))
        let text = String(decoding: try JSONEncoder().encode(list), as: UTF8.self)
        expect(list.ok && text.contains("\"status\":\"reachable\"") && !text.contains(token), "machine list: status, never the token")
        let addedText = String(decoding: try JSONEncoder().encode(added), as: UTF8.self)
        expect(!addedText.contains(token), "machine add's reply has no token")

        lock.lock(); answer = .unreachable; lock.unlock()
        state.refreshNow()
        await settle(3)
        expect(state.remoteMachines.first?.status == .unreachable && state.remoteMachines.first?.lastSeen == seen,
               "unreachable keeps the last-seen time")
        expect(state.remoteMachines.first?.groups.isEmpty == true, "and shows no stale rows")

        // Parsed outside `expect`: its autoclosure can't throw on the macOS compiler.
        let remove = try ControlRequest.parse(["machine", "remove", "build-box"])
        expect(state.controlReply(remove).ok && state.remoteMachines.isEmpty, "remove")
        expect(state.controlReply(remove).error?.exit == 6, "remove twice: not found")
    }

    @MainActor
    static func main() async throws {
        precondition(ProcessInfo.processInfo.environment["SERVICES_HUB_HOME_DIRECTORY"] != nil)
        if CommandLine.arguments.count == 3 {
            let test = CommandLine.arguments[2]
            if test == "menu-actions" { try testRowMenuActions() }
            else { try await testRemovalLists(test) }
            return
        }
        let heartbeatState = ServicesAppState(defaults: MemoryDefaults(), monitorsEnabled: false)
        let heartbeatTime = Date(timeIntervalSince1970: 5_000)
        heartbeatState.publishWidgetSnapshot(now: heartbeatTime)
        expect(WidgetSharedStore.read()?.updatedAt == heartbeatTime, "widget initial heartbeat written")
        heartbeatState.publishWidgetSnapshot(now: heartbeatTime.addingTimeInterval(30))
        expect(WidgetSharedStore.read()?.updatedAt == heartbeatTime, "unchanged widget writes are rate limited")
        heartbeatState.publishWidgetSnapshot(now: heartbeatTime.addingTimeInterval(60))
        expect(WidgetSharedStore.read()?.updatedAt == heartbeatTime.addingTimeInterval(60), "unchanged live state refreshes heartbeat")
        try testExternalManifestRefresh()
        try testLosslessEdit()
        try testReadOnlyAndQueuedAuthority()
        try testAgentCommands()
        try testSecretCommand()
        try testScanCurationCommands()
        try testFavoritesAcrossAddFromScan()
        try testManualModeAndFolders()
        try testAddFromFileJoinsManualList()
        try await testClosedIdleWithWantedSupervisedAndObserveOnly()
        try await testPairedMachines()
        testRetryBudget()
        precondition(ProcessInfo.processInfo.environment["SERVICES_HUB_HOME_DIRECTORY"] != nil)
        let defaults = MemoryDefaults()
        let queue = DispatchQueue(label: "test.lifecycle")
        var actions: [String] = [] // read only after queue.sync drains the serial writer
        let fixture = ServiceManifest(id: "org.example.lifecycle", name: "Lifecycle",
            command: "/usr/bin/true", mode: .supervised,
            healthcheck: HealthCheck(type: .pidfile, path: Paths.home + "/absent.pid"))
        try ManifestStore.writeManifest(fixture)
        let state = ServicesAppState(defaults: defaults, serviceQueue: queue,
            startService: { actions.append("start:" + $0.command) },
            stopService: { actions.append("stop:" + $0.command) }, monitorsEnabled: false)
        let generation = state.managed.first { $0.id == fixture.id }!.generation
        defaults.set(true, forKey: ServicesAppState.manifestWantedKey(fixture.id))
        state.trustManaged(generation)
        state.reloadManaged()
        state.toggleManaged(generation)
        queue.sync {}
        expect(actions.isEmpty, "trusted legacy wanted=true remains observe-only; trust and toggle cannot control")
        expect(!state.managed[0].wanted, "legacy intent is ignored without explicit opt-in")

        expect(state.setControlAllowed(generation, allowed: true), "trusted generation can explicitly opt in")
        expect(!defaults.bool(forKey: ServicesAppState.manifestWantedKey(fixture.id)), "opt-in discards legacy wanted intent")
        // Deterministically hold an admitted start until persistent intent changes.
        queue.suspend()
        state.toggleManaged(generation)
        defaults.set(false, forKey: ServicesAppState.manifestWantedKey(fixture.id))
        queue.resume(); queue.sync {}
        expect(actions.isEmpty, "queued start must not run after external wanted=false")
        state.refreshStatus()
        expect(!state.managed[0].wanted, "poll must reconcile externally changed intent for UI and CLI")

        queue.suspend()
        state.toggleManaged(generation) // start
        state.toggleManaged(generation) // stop before start executes
        queue.resume(); queue.sync {}
        expect(actions == ["stop:/usr/bin/true"], "explicit UI stop cancels queued start")
        actions.removeAll()

        // Live disk bytes are authoritative even before a vnode watcher reload.
        queue.suspend()
        state.toggleManaged(generation)
        let original = try Data(contentsOf: URL(fileURLWithPath: generation.sourcePath))
        let target = URL(fileURLWithPath: generation.sourcePath).resolvingSymlinksInPath()
        try (original + Data([32])).write(to: target)
        queue.resume(); queue.sync {}
        expect(actions.isEmpty, "edited/untrusted bytes must cancel queued start")
        try original.write(to: target)
        state.reloadManaged()

        let current = state.managed[0].generation
        let model = ServiceFormModel(editing: fixture, generation: current)
        model.command = "/usr/bin/false"
        state.saveFromForm(model)
        queue.sync {}
        expect(actions.isEmpty, "edit revokes control and never restarts either generation")
        expect(!state.managed[0].canControl, "edited generation requires a fresh opt-in")
        actions.removeAll()

        // Recheck after the potentially slow stop in an edit restart as well.
        let stopChangedIntent = ServicesAppState(defaults: defaults, serviceQueue: queue,
            startService: { actions.append("start:" + $0.command) },
            stopService: { _ in defaults.set(false, forKey: ServicesAppState.manifestWantedKey(fixture.id)) },
            monitorsEnabled: false)
        let next = stopChangedIntent.managed[0]
        let edit = ServiceFormModel(editing: next.manifest, generation: next.generation)
        edit.name = "Renamed display"
        stopChangedIntent.saveFromForm(edit)
        queue.sync {}
        expect(actions.isEmpty, "wanted=false during restart stop must prevent the following start")

        // Cooperative trust/edit still never establish intent or invoke lifecycle.
        let cooperative = ServiceManifest(id: "org.example.cooperative", name: "Cooperative",
            command: "/usr/bin/true", mode: .cooperative, healthcheck: HealthCheck(type: .pidfile))
        try ManifestStore.writeManifest(cooperative)
        state.reloadManaged()
        let row = state.managed.first { $0.id == cooperative.id }!
        state.trustManaged(row.generation)
        let cooperativeEdit = ServiceFormModel(editing: cooperative, generation: row.generation)
        cooperativeEdit.name = "Cooperative edit"
        state.saveFromForm(cooperativeEdit)
        queue.sync {}
        expect(actions.isEmpty, "cooperative trust/edit cannot start or stop")
        expect(defaults.object(forKey: ServicesAppState.manifestWantedKey(cooperative.id)) == nil,
               "cooperative edit cannot write persisted intent")
        // Stop & Remove must revoke any previously admitted supervised start.
        state.reloadManaged()
        let removing = state.managed.first { $0.id == fixture.id }!
        expect(state.setControlAllowed(removing.generation, allowed: true), "explicitly re-opt edited generation")
        queue.suspend()
        state.toggleManaged(removing.generation)
        state.deleteService(removing.generation, stopProcess: true)
        queue.resume(); queue.sync {}
        expect(actions == ["stop:/usr/bin/false"], "Stop & Remove must cancel queued starts")
        expect(!defaults.bool(forKey: ServicesAppState.manifestWantedKey(fixture.id)),
               "Stop & Remove persists off intent")
        testPresence()
        try await testAgentTransport()
        try await testUnchangedPollPublishesNothing()
        try await testProbeRoundSharesOneProcessSnapshot()
        try testFavoritesSettingsAndRelaunch()
        try await testRefreshOnOpenAndIdle()
        try await testTrustEditSettingsAndQuit()
        print("AppStateLifecycleTests: PASS (\(checks) checks)")
    }
}
