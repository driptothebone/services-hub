import AppKit
import Foundation
import SwiftUI
#if canImport(WidgetKit)
import WidgetKit
#endif

/// State for Services Hub: discovery, trust, start/stop, and status polling of
/// user-defined, manifest-driven services. There are no first-party rows anymore:
/// cross-app switches are plain `switch` manifests.
final class ServicesAppState: ObservableObject {
    /// User-supplied, manifest-driven services. Built from the JSON in
    /// `services-enabled/` at launch and kept live by the directory watcher.
    /// Publishes like `@Published`, but only when the rows really change:
    /// every status tick writes rows back, and an unconditional publish
    /// redrew every SwiftUI view on every poll with nothing changed (#20).
    var managed: [ManagedServiceState] = [] {
        willSet { if newValue != managed { objectWillChange.send() } }
    }
    /// Probe bookkeeping per exact generation. Kept out of `managed` on
    /// purpose: it changes on every probe, so inside a row it would make
    /// every poll look like a visible change.
    private struct ProbeRecord {
        var observedAt: Date
        var misses: Int
    }
    private var probeRecords: [ManifestGeneration: ProbeRecord] = [:]

    /// When this exact generation last received a real observation (CLI `list`).
    func lastObservedAt(_ generation: ManifestGeneration) -> Date? { probeRecords[generation]?.observedAt }
    /// The last scan's results: what the automatic view shows (#28). Filled
    /// by a scan when the popover or window opens, on Refresh, on the
    /// optional auto-refresh timer, and by the sheet's and CLI's Scan.
    /// Curation saved under a pre-#32 port-only scan key moves to the
    /// address-bearing key as soon as a scan shows that row.
    @Published var discoveryResults: [DiscoveredService] = [] {
        didSet { curation.migrateLegacyScanKeys(discoveryResults) }
    }
    @Published var discoveryInProgress = false
    /// When `discoveryResults` was scanned; nil before the first scan.
    @Published private(set) var lastScanAt: Date?
    /// Settings › Discovery "Refresh automatically" (off by default).
    @Published var autoRefresh: AutoRefresh = .off {
        didSet {
            defaults.set(autoRefresh.rawValue, forKey: AutoRefresh.defaultsKey)
            refreshCoordinator?.setAutoRefresh(autoRefresh)
        }
    }
    /// The automatic view's System section: collapsed by default, per session.
    @Published var showSystemSection = false
    /// When the app scans and probes: idle while the popover and window are
    /// closed (#28). Set once in `init`.
    private(set) var refreshCoordinator: RefreshCoordinator!
    @Published var presentingDiscovery = false
    /// Injectable so tests never enumerate this machine's processes or services.
    var discoveryScanner: ServiceDiscoveryScanner = .live()
    /// Discovery's "Show system" switch (Settings › Discovery and the scan
    /// sheet). Off by default: Apple/system processes stay out of the way.
    @Published var showSystemDiscovery = false {
        didSet { defaults.set(showSystemDiscovery, forKey: CurationStore.showSystemKey) }
    }
    /// The dashboard's "Show hidden" switch; per window session only.
    @Published var showHiddenServices = false
    /// Bumped on every rename/hide so scan rows redraw.
    @Published private(set) var curationRevision = 0
    /// Paired machines (#28 phase 3), in `machines.json` order. Each is asked
    /// for a scan whenever this Mac scans (open, Refresh, auto-refresh).
    @Published var remoteMachines: [RemoteMachineState] = []
    /// nil in fixture states (no monitors): the live machines file is never read.
    var machineStore: MachineStore?
    /// One request to one machine; blocking, run off the main thread.
    var fetchMachine: (PairedMachine, String) -> RemoteFetchOutcome = { RemoteMachines.fetch($0, token: $1) }
    var machineFetchInFlight = false
    var curation: CurationStore { CurationStore(defaults: defaults) }
    /// Manual mode (#28 phase 2): the mode, the owner's folders and picks,
    /// as last read from or written to `my-list.json`.
    @Published private(set) var myList = MyList()
    /// `my-list.json` is foreign, newer or unreadable: the app shows the
    /// automatic view and refuses every change to the list (never overwrites).
    @Published private(set) var myListRefused = false
    var myListStore: MyListStore { MyListStore(path: Paths.myListFile) }

    private static let sharedServiceQueue = DispatchQueue(label: "ServicesApp.services")
    private let serviceQueue: DispatchQueue
    private let defaults: UserDefaults
    private let startService: (ServiceManifest) -> Void
    private let stopService: (ServiceManifest) -> Void
    private let monitorsEnabled: Bool
    private let watchManifestFiles: Bool
    /// One status probe of one item; runs off the main thread. The round is
    /// shared by every item probed in the same refresh, so all their pgrep
    /// checks read one own-user process snapshot.
    typealias StatusProbe = (ServiceManifest, ProcessSnapshotRound) -> Services.Observation
    private let statusProbe: StatusProbe
    /// Live monitors probe; a test that injects `statusProbe` probes on
    /// request only (no timer, watcher, autostart or widget reload).
    private let probesEnabled: Bool
    private var refreshInFlight = false
    /// Exact generations hidden while Stop & Remove waits on the serial lifecycle
    /// queue. A changed/re-added manifest is a new generation and remains visible.
    private var pendingRemovals = Set<ManifestGeneration>()
    /// Supervised-mode respawn throttle, keyed by wanted-key.
    private var respawnBudgets: [ManifestGeneration: RespawnBudget] = [:]

    /// Where `secret set|remove` stores values: the login Keychain, as the
    /// editor does. Tests swap in an in-memory store.
    var secretKeychain: ServiceKeychain = LoginServiceKeychain()

    /// Injectable owners let lifecycle tests exercise this state machine without
    /// launching services, accessing login items, or publishing widget reloads.
    /// Filesystem tests can opt into just the manifest watchers.
    init(defaults: UserDefaults = .standard,
         serviceQueue: DispatchQueue = ServicesAppState.sharedServiceQueue,
         startService: @escaping (ServiceManifest) -> Void = Services.startManifest,
         stopService: @escaping (ServiceManifest) -> Void = Services.stopManifest,
         monitorsEnabled: Bool = true,
         statusProbe: StatusProbe? = nil,
         refreshTimers: RefreshTimerScheduling = MainRunLoopTimers(),
         watchManifestFiles: Bool? = nil) {
        self.defaults = defaults
        self.serviceQueue = serviceQueue
        self.startService = startService
        self.stopService = stopService
        self.monitorsEnabled = monitorsEnabled
        self.watchManifestFiles = watchManifestFiles ?? monitorsEnabled
        self.statusProbe = statusProbe ?? { Services.observation($0, processes: $1) }
        self.probesEnabled = monitorsEnabled || statusProbe != nil
        self.showSystemDiscovery = defaults.bool(forKey: CurationStore.showSystemKey)
        self.presence = AppPresence.load(from: defaults)
        self.autoRefresh = AutoRefresh.load(from: defaults)
        // Nothing is scheduled here: no status timer, scan or probe until the
        // popover or window opens, Refresh, or "Refresh automatically" (#28).
        refreshCoordinator = RefreshCoordinator(
            timers: refreshTimers, statusInterval: HealthProbeSchedule.tick,
            statusTolerance: HealthProbeSchedule.slack, statusEnabled: probesEnabled,
            startScan: { [weak self] in self?.performScan() },
            statusTick: { [weak self] in self?.refresh(.due) },
            statusAll: { [weak self] in self?.refreshStatus() })
        refreshCoordinator.setAutoRefresh(autoRefresh)
        ManifestStore.ensureScaffold()
        loadManaged()
        loadMyList()
        if self.watchManifestFiles { startWatchingEnabledDir() }
        if monitorsEnabled {
            machineStore = MachineStore(directory: Paths.pluginsRoot)
            reloadMachines()
            autoStartSupervisedServices()
        }
    }

    // MARK: - Refresh on open (#28)

    /// The popover or window became visible: last results at once, then one
    /// background scan and one status pass.
    func surfaceOpened(_ surface: RefreshSurface) { refreshCoordinator.opened(surface) }

    func surfaceClosed(_ surface: RefreshSurface) { refreshCoordinator.closed(surface) }

    /// The Refresh button and `services-hub refresh`: status of every item now
    /// and one scan (unless one is already running).
    func refreshNow() { refreshCoordinator.refreshNow() }

    static func trustKey(_ id: String) -> String { "service.trust.\(id)" }
    /// Persistent on/off intent — meaningful only for supervised-mode services.
    static func manifestWantedKey(_ id: String) -> String { "service.manifest.\(id)" }

    static func controlKey(_ id: String) -> String { "service.control-generation.\(id)" }

    static func controlToken(_ generation: ManifestGeneration) -> String {
        let fields = [generation.id, generation.sourcePath, generation.contentHash, generation.filesystemIdentity]
        return ManifestStore.sha256(try! JSONEncoder().encode(fields))
    }

    private static func authorized(_ state: ManagedServiceState, defaults: UserDefaults) -> Bool {
        defaults.string(forKey: controlKey(state.id)) == controlToken(state.generation)
            && defaults.string(forKey: trustKey(state.id)) == state.contentHash
            && ManifestStore.matches(state.generation)
    }

    /// Opt-in is separate from trust, binds to the exact generation, and never
    /// starts/stops anything by itself. Old wanted flags never migrate into control.
    @discardableResult
    func setControlAllowed(_ generation: ManifestGeneration, allowed: Bool) -> Bool {
        guard let idx = managed.firstIndex(where: { $0.generation == generation }),
              ManifestStore.matches(generation) else { return false }
        if allowed {
            // Observe-only items have no channel to control: nothing to opt into.
            guard managed[idx].manifest.hasControlChannel else { return false }
            guard defaults.string(forKey: Self.trustKey(generation.id)) == generation.contentHash else { return false }
            if defaults.string(forKey: Self.controlKey(generation.id)) == Self.controlToken(generation) { return true }
        }
        defaults.set(allowed ? Self.controlToken(generation) : nil, forKey: Self.controlKey(generation.id))
        defaults.set(false, forKey: Self.manifestWantedKey(generation.id))
        managed[idx].controlAllowed = allowed
        managed[idx].wanted = false
        managed[idx].control.cancelPendingRequest()
        respawnBudgets[generation] = nil
        return true
    }

    /// Build row state from disk, preserving live running/fault for services that
    /// are still present, and computing trust = (stored hash == current file hash).
    private func buildManaged(_ loaded: [LoadedManifest]) -> [ManagedServiceState] {
        return loaded.compactMap { lm in
            let generation = ManifestGeneration(
                id: lm.manifest.id,
                sourcePath: lm.sourcePath,
                contentHash: lm.contentHash,
                filesystemIdentity: lm.filesystemIdentity
            )
            guard !pendingRemovals.contains(generation) else { return nil }
            let target = CurationTarget.item(lm.manifest.id)
            let trusted = defaults.string(forKey: Self.trustKey(lm.manifest.id)) == lm.contentHash
            let prior = managed.first { $0.generation == generation }
            var wanted = false
            let controlAllowed = defaults.string(forKey: Self.controlKey(lm.manifest.id)) == Self.controlToken(generation)
            if trusted && controlAllowed && lm.manifest.resolvedMode == .supervised {
                let key = Self.manifestWantedKey(lm.manifest.id)
                defaults.register(defaults: [key: lm.manifest.autostart])
                wanted = defaults.bool(forKey: key)
            }
            return ManagedServiceState(
                manifest: lm.manifest,
                sourcePath: lm.sourcePath,
                contentHash: lm.contentHash,
                filesystemIdentity: lm.filesystemIdentity,
                control: prior?.control ?? CooperativeServiceState(running: false),
                wanted: wanted,
                actionNotice: prior?.actionNotice,
                fault: prior?.fault,
                trusted: trusted,
                controlAllowed: controlAllowed,
                portInUseByOther: prior?.portInUseByOther ?? false,
                displayNameOverride: curation.name(target),
                hidden: curation.isHidden(target)
            )
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Rows from disk; a generation that left the list also loses its probe
    /// record, exactly as its row's observation used to go with the row.
    private func replaceManaged(_ loaded: [LoadedManifest]) {
        let rows = buildManaged(loaded)
        if watchManifestFiles { updateManifestTargetWatches(for: rows) }
        reconcileManaged(rows)
    }

    /// A removed item must leave the widget snapshot even if health probes
    /// are idle or busy. The two in-app lists observe the same inventory.
    private func reconcileManaged(_ rows: [ManagedServiceState]) {
        let live = Set(rows.map(\.generation))
        probeRecords = probeRecords.filter { live.contains($0.key) }
        let liveIDs = Set(rows.map(\.id))
        let removed = managed.contains { !liveIDs.contains($0.id) }
        managed = rows
        if removed { publishWidgetSnapshot() }
    }

    private func loadManaged() {
        replaceManaged(ManifestStore.loadEnabled())
    }

    /// Re-scan after the watcher fires. Services whose manifest vanished are dropped
    /// from the list but NOT killed (least-surprising, mirrors systemd reload). A
    /// changed file flips its row back to untrusted until re-approved. A new or
    /// changed generation has never been probed, so the scheduled pass covers it;
    /// forcing here would let a CLI loop (every command reloads) hammer services.
    func reloadManaged() {
        refreshManifestFiles(rebuild: true)
        refresh(.due)
    }

    enum TrustOutcome: Equatable {
        case trusted
        /// Trusted, and a supervised item that was opted in and on was queued to start.
        case trustedAndStarting
    }

    /// Approve this exact file content; persist the hash so an edit re-prompts.
    /// A supervised service that is already wanted starts immediately on trust;
    /// cooperative services never launch from a trust action. The Trust button
    /// and `services-hub trust <id> --yes` (#31) both come here; nil = refused
    /// (the row is gone or the file changed under it).
    @discardableResult
    func trustManaged(_ generation: ManifestGeneration) -> TrustOutcome? {
        guard let idx = managed.firstIndex(where: { $0.generation == generation }) else { return nil }
        guard ManifestStore.matches(generation) else { return nil }
        defaults.set(managed[idx].contentHash, forKey: Self.trustKey(generation.id))
        managed[idx].trusted = true
        if managed[idx].canControl, managed[idx].mode == .supervised, managed[idx].wanted {
            enqueueSupervisedStart(managed[idx])
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in self?.refreshStatus(forcing: [generation]) }
            return .trustedAndStarting
        }
        return .trusted
    }

    /// `services-hub untrust <id> --yes` (#31): withdraw the approval. Clears
    /// the trust hash and, like `control <id> off`, the control permission,
    /// the supervised on intent and a pending request, so trusting again later
    /// never revives an old opt-in. Never starts or stops anything; a running
    /// service keeps running.
    @discardableResult
    func untrustManaged(_ generation: ManifestGeneration) -> Bool {
        guard let idx = managed.firstIndex(where: { $0.generation == generation }) else { return false }
        defaults.set(nil, forKey: Self.trustKey(generation.id))
        defaults.set(nil, forKey: Self.controlKey(generation.id))
        defaults.set(false, forKey: Self.manifestWantedKey(generation.id))
        managed[idx].trusted = false
        managed[idx].controlAllowed = false
        managed[idx].wanted = false
        managed[idx].control.cancelPendingRequest()
        respawnBudgets[generation] = nil
        return true
    }

    // MARK: - Live refresh (watch services-enabled/)

    private var watchedDirectoryIdentity: String?
    private var dirSource: DispatchSourceFileSystemObject?
    private var targetSources: [ManifestGeneration: DispatchSourceFileSystemObject] = [:]
    private var reloadPending = false

    deinit {
        dirSource?.cancel()
        for source in targetSources.values { source.cancel() }
    }

    private func watchManifestPath(_ path: String, mask: DispatchSource.FileSystemEvent) -> DispatchSourceFileSystemObject? {
        let fd = open(path, O_EVTONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: mask, queue: .main)
        source.setEventHandler { [weak self] in self?.scheduleManagedReload() }
        // Capture this source's descriptor: cancellation must never close its replacement.
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    private func startWatchingEnabledDir() {
        dirSource?.cancel()
        watchedDirectoryIdentity = ManifestStore.filesystemIdentity(at: Paths.pluginsEnabled)
        dirSource = watchManifestPath(Paths.pluginsEnabled, mask: [.write, .rename, .delete, .revoke])
    }

    /// Unlinking/renaming a symlink's target leaves the enabled directory
    /// unchanged. Watch the resolved file too, including for links out of config.
    private func updateManifestTargetWatches(for rows: [ManagedServiceState]) {
        let live = Set(rows.map(\.generation))
        for key in targetSources.keys where !live.contains(key) {
            targetSources.removeValue(forKey: key)?.cancel()
        }
        for key in live where targetSources[key] == nil {
            guard (try? FileManager.default.destinationOfSymbolicLink(atPath: key.sourcePath)) != nil else { continue }
            targetSources[key] = watchManifestPath(key.sourcePath, mask: [.rename, .delete, .revoke])
        }
    }

    /// The status tick remains a fallback for in-place target edits, failed
    /// watches, and an enabled directory recreated after its old inode vanished.
    func refreshManifestFiles(rebuild: Bool = false) {
        if watchManifestFiles, watchedDirectoryIdentity != ManifestStore.filesystemIdentity(at: Paths.pluginsEnabled) {
            startWatchingEnabledDir()
        }
        let loaded = ManifestStore.loadEnabled()
        let generations = Set(loaded.map {
            ManifestGeneration(id: $0.manifest.id, sourcePath: $0.sourcePath,
                               contentHash: $0.contentHash, filesystemIdentity: $0.filesystemIdentity)
        })
        if rebuild || generations != Set(managed.map(\.generation)) {
            replaceManaged(loaded)
        }
    }

    /// Debounce bursts of FS events into a single reload.
    private func scheduleManagedReload() {
        guard !reloadPending else { return }
        reloadPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.reloadPending = false
            self?.reloadManaged()
        }
    }

    func logDiagnostic(_ message: String) {
        Diagnostics.log(message, to: Paths.servicesLog)
    }

    // MARK: - Supervised lifecycle (autostart + respawn)
    //
    // Applies ONLY to services whose manifest resolves to `.supervised`. Cooperative
    // services are owned elsewhere; Services Hub never enforces state on them.

    func autoStartSupervisedServices() {
        for state in managed where state.mode == .supervised && state.wanted && state.canControl {
            enqueueSupervisedStart(state)
        }
    }


    /// Recheck persisted intent AND exact trusted disk generation at execution,
    /// not just admission. A stop/edit while this serial queue is busy cancels
    /// stale starts instead of reviving the old service after the user's stop.
    private func enqueueSupervisedStart(_ state: ManagedServiceState) {
        let defaults = self.defaults
        let start = startService
        serviceQueue.async {
            let allowed = {
                defaults.bool(forKey: Self.manifestWantedKey(state.id))
                    && Self.authorized(state, defaults: defaults)
            }
            guard allowed() else { return }
            start(state.manifest)
        }
    }

    /// Defaults are the source of supervised intent. Refresh presentation too;
    /// otherwise an external false value still leaves the UI/CLI saying wanted.
    /// Runs on every status tick: rows are written only when a value differs.
    private func reconcileSupervisedIntent() {
        for idx in managed.indices {
            let row = managed[idx]
            let trusted = defaults.string(forKey: Self.trustKey(row.id)) == row.contentHash
                && ManifestStore.matches(row.generation)
            let controlAllowed = defaults.string(forKey: Self.controlKey(row.id)) == Self.controlToken(row.generation)
            let wanted = row.mode == .supervised && trusted && controlAllowed
                && defaults.bool(forKey: Self.manifestWantedKey(row.id))
            if row.trusted != trusted || row.controlAllowed != controlAllowed || row.wanted != wanted {
                managed[idx].trusted = trusted
                managed[idx].controlAllowed = controlAllowed
                managed[idx].wanted = wanted
            }
        }
    }

    func maybeRespawn(_ state: ManagedServiceState, restart: String, isRunning: Bool, now: Date = Date()) {
        let wantedKey = Self.manifestWantedKey(state.id)
        guard state.canControl else { return }
        guard restart != "no" else { return }   // honor "Leave it stopped"
        guard defaults.bool(forKey: wantedKey) else { return }
        guard !isRunning, Services.ownedIdentity(state.manifest) == nil else { return }
        var budget = respawnBudgets[state.generation] ?? RespawnBudget()
        guard budget.admit(now: now) else {
            if budget.exhausted, let idx = managed.firstIndex(where: { $0.generation == state.generation }) {
                managed[idx].fault = "Restart retry limit reached. Turn off and on to retry."
            }
            return
        }
        respawnBudgets[state.generation] = budget
        enqueueSupervisedStart(state)
    }

    // MARK: - Status polling

    /// Which items a refresh re-probes; the rest keep their last observation.
    private enum ProbeScope { case due, all, items(Set<ManifestGeneration>) }
    /// Forced probes asked for while a refresh was in flight; they run right
    /// after it instead of being dropped.
    private var deferredForceAll = false
    private var deferredForce = Set<ManifestGeneration>()

    /// Re-probe every item now (popover or window opening, Refresh).
    func refreshStatus() { refresh(.all) }

    /// Re-probe these items now, after a start/stop on them.
    func refreshStatus(forcing generations: Set<ManifestGeneration>) { refresh(.items(generations)) }

    /// A tick probes only items whose health-check interval has elapsed
    /// (`HealthProbeSchedule`), so a watched app isn't hit every 2 s. A
    /// due-only pass probes nothing while the app is idle (#28): only the
    /// tick (only while open) and forced passes do.
    private func refresh(_ scope: ProbeScope) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.refresh(scope) }
            return
        }
        refreshManifestFiles()
        reconcileSupervisedIntent()
        guard probesEnabled else { return }
        if case .due = scope, !refreshCoordinator.watching { return }
        guard !refreshInFlight else {
            switch scope {
            case .due: break // the next tick covers it
            case .all: deferredForceAll = true
            case .items(let generations): deferredForce.formUnion(generations)
            }
            return
        }

        let now = Date()
        let items = managed.map { (key: $0.generation, manifest: $0.manifest) }
        let force: Set<ManifestGeneration>
        switch scope {
        case .due: force = []
        case .all: force = Set(items.map(\.key))
        case .items(let generations): force = generations
        }
        let lastProbe = probeRecords.mapValues(\.observedAt)
        let due = HealthProbeSchedule.due(items, lastProbe: lastProbe, now: now, force: force)
        // A tick with nothing due skips the thread hop; only the widget
        // heartbeat (written at most once a minute) still runs.
        guard !due.isEmpty else {
            publishWidgetSnapshot()
            return
        }
        refreshInFlight = true
        let probe = statusProbe
        DispatchQueue.global(qos: .utility).async { [weak self] in
            // One reading of our own user's processes for every pgrep check
            // in this round (#20); pgrep is launched only for a pattern it
            // does not match. Nothing is read when no due item has a pgrep
            // check, and a later round never reuses it.
            let processes = ProcessSnapshotRound()
            let managedStatuses = items.filter { due.contains($0.key) }.map { generation, manifest in
                let observation = probe(manifest, processes)
                return ManagedStatus(
                    generation: generation,
                    running: observation.running,
                    fault: Services.manifestFault(manifest) ?? observation.healthFault,
                    portInUseByOther: observation.portInUseByOther,
                    observedAt: now,
                    probeFailure: observation.probeFailure,
                    listener: observation.listener
                )
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.applyManagedStatuses(managedStatuses)
                self.refreshInFlight = false
                if self.deferredForceAll {
                    self.deferredForceAll = false
                    self.deferredForce = []
                    self.refresh(.all)
                } else if !self.deferredForce.isEmpty {
                    let generations = self.deferredForce
                    self.deferredForce = []
                    self.refresh(.items(generations))
                }
            }
        }
    }

    private struct ManagedStatus {
        let generation: ManifestGeneration
        let running: Bool
        let fault: String?
        let portInUseByOther: Bool
        let observedAt: Date
        let probeFailure: HealthProbeFailure?
        let listener: ListenerEvidence
    }

    /// Only probed items arrive here; skipped ones keep their state, fault and
    /// respawn decision until their next probe. A single failed probe of a
    /// running item whose listener is still open (or could not be looked up)
    /// is held: the row stays as last observed until the next probe confirms
    /// it (`HealthProbeHold`). Every hold, drop and recovery is logged with
    /// its reason. Holding never sets a stopped row running.
    private func applyManagedStatuses(_ statuses: [ManagedStatus]) {
        for status in statuses {
            guard let idx = managed.firstIndex(where: { $0.generation == status.generation }) else { continue }
            let wasRunning = managed[idx].running
            let previousMisses = probeRecords[status.generation]?.misses ?? 0
            let decision = HealthProbeHold.decide(probeRunning: status.running, listener: status.listener,
                                                  wasRunning: wasRunning, misses: previousMisses)
            probeRecords[status.generation] = ProbeRecord(observedAt: status.observedAt, misses: decision.misses)
            let label = ControlSafety.safeLabel(managed[idx].id) ? managed[idx].id : "(withheld id)"
            if let line = HealthProbeHold.diagnostic(id: label, failure: status.probeFailure, listener: status.listener,
                                                     wasRunning: wasRunning, previousMisses: previousMisses,
                                                     decision: decision) {
                Services.logHealthProbe(line)
            }
            // A held miss changes nothing visible and makes no respawn decision.
            if decision.held { continue }
            let observedStateChanged = wasRunning != status.running
            // Equal values are not written back: an unchanged poll costs no
            // row copy and publishes nothing (see `managed`).
            var control = managed[idx].control
            control.observe(running: status.running)
            if control != managed[idx].control { managed[idx].control = control }
            if managed[idx].portInUseByOther != status.portInUseByOther { managed[idx].portInUseByOther = status.portInUseByOther }
            if observedStateChanged { managed[idx].actionNotice = nil }
            if managed[idx].fault != status.fault { managed[idx].fault = status.fault }
            // Supervised services get respawned toward their persisted intent.
            // Never auto-run an untrusted service; never enforce on cooperative ones.
            guard managed[idx].mode == .supervised, managed[idx].canControl else { continue }
            let manifest = managed[idx].manifest
            maybeRespawn(
                managed[idx],
                restart: manifest.restart ?? "on-failure",
                isRunning: status.running
            )
        }
        publishWidgetSnapshot()
    }

    // MARK: - Widget snapshot

    /// nil until the first publish, so an initial *empty* service list (signature
    /// "") still writes once instead of being mistaken for "unchanged".
    private var lastWidgetSignature: String?
    private var lastWidgetWrite: Date?

    /// Publish changes immediately and a bounded heartbeat while the app lives.
    /// A quiet but healthy app must not age into the widget's stale state.
    func publishWidgetSnapshot(now: Date = Date()) {
        // Hidden rows stay monitored but out of every surface, the widget included.
        let rows: [ServiceStatusSnapshot.Row] = managed.filter { !$0.hidden }.map { svc -> ServiceStatusSnapshot.Row in
            let state: ServiceStatusSnapshot.State
            switch svc.mode {
            case .supervised:
                // Intent-driven: wanted-but-down is failed/starting, not "off".
                if svc.running { state = .running }
                else if !svc.wanted { state = .off }
                else if svc.fault != nil { state = .failed }
                else { state = .starting }
            case .cooperative:
                switch svc.control.displayState {
                case .running: state = .running
                case .starting: state = svc.fault == nil ? .starting : .failed
                case .stopping: state = .stopping
                case .off: state = svc.fault == nil ? .off : .failed
                }
            }
            return ServiceStatusSnapshot.Row(id: svc.id, name: svc.name, state: state, fault: svc.fault)
        }
        // Encode the rows for the change-signature so ANY observable field (state,
        // name, fault) republishes — and it can't drift as Row gains fields.
        // Sorted keys: macOS does not keep a struct's key order stable between
        // encodes, so unsorted output made unchanged rows look changed (#30).
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let signature = (try? encoder.encode(rows)).map { String(decoding: $0, as: UTF8.self) }
        let changed = signature != lastWidgetSignature
        let age = lastWidgetWrite.map { now.timeIntervalSince($0) }
        guard changed || age == nil || age! < 0 || age! >= ServiceStatusSnapshot.heartbeatInterval else { return }
        lastWidgetSignature = signature
        lastWidgetWrite = now
        WidgetSharedStore.write(ServiceStatusSnapshot(updatedAt: now, rows: rows))
        // Heartbeats keep the disk timestamp live without exhausting WidgetKit's
        // reload budget. Its scheduled refresh reads the latest heartbeat.
        if changed { reloadWidgetTimelines() }
    }

    private func reloadWidgetTimelines() {
        guard monitorsEnabled else { return }
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }

    // MARK: - Toggles (mode-dependent)
    //
    // Supervised: the switch is persistent INTENT (`wanted`) — never set `running`
    // optimistically; polling discovers state and respawn enforces intent.
    // Cooperative: the switch sends exactly one start/stop request derived from
    // observed state and never becomes a keep-running/keep-stopped policy.

    func toggleManaged(_ generation: ManifestGeneration) {
        guard let idx = managed.firstIndex(where: { $0.generation == generation }) else { return }
        guard Self.authorized(managed[idx], defaults: defaults) else { return }
        switch managed[idx].mode {
        case .supervised: toggleSupervised(idx)
        case .cooperative: toggleCooperative(generation, idx)
        }
    }

    @discardableResult
    func requestManaged(_ generation: ManifestGeneration, start: Bool) -> Bool {
        guard let idx = managed.firstIndex(where: { $0.generation == generation }),
              Self.authorized(managed[idx], defaults: defaults) else { return false }
        if managed[idx].mode == .supervised {
            reconcileSupervisedIntent()
            if managed[idx].wanted != start { toggleSupervised(idx) }
            else if !start { enqueueStop(managed[idx]) }
        } else {
            guard managed[idx].control.canRequestAction else { return false }
            toggleCooperative(generation, idx, requested: start ? .start : .stop)
        }
        return true
    }

    private func enqueueStop(_ state: ManagedServiceState) {
        let defaults = self.defaults
        let stop = stopService
        serviceQueue.async {
            guard Self.authorized(state, defaults: defaults),
                  !defaults.bool(forKey: Self.manifestWantedKey(state.id)) else { return }
            stop(state.manifest)
        }
    }

    private func toggleSupervised(_ idx: Int) {
        reconcileSupervisedIntent()
        let want = !managed[idx].wanted
        managed[idx].wanted = want
        if !want { managed[idx].fault = nil }
        let id = managed[idx].id
        let generation = managed[idx].generation
        defaults.set(want, forKey: Self.manifestWantedKey(id))
        if want {
            respawnBudgets[generation] = RespawnBudget(lastAttempt: Date())
            enqueueSupervisedStart(managed[idx])
        } else {
            enqueueStop(managed[idx])
        }
        // Serial queue: this re-probe runs once the start/stop above has finished.
        serviceQueue.async { [weak self] in self?.refreshStatus(forcing: [generation]) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in self?.refreshStatus(forcing: [generation]) }
    }

    private func toggleCooperative(_ generation: ManifestGeneration, _ idx: Int, requested: CooperativeServiceAction? = nil) {
        let requestedAction = requested ?? (managed[idx].running ? .stop : .start)
        guard let action = managed[idx].control.request(requestedAction) else { return }
        guard let requestID = managed[idx].control.requestID else { return }
        managed[idx].actionNotice = nil
        managed[idx].fault = nil
        let manifest = managed[idx].manifest
        let start = startService
        let stop = stopService
        let state = managed[idx]
        let defaults = self.defaults
        serviceQueue.async { [weak self] in
            guard Self.authorized(state, defaults: defaults) else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, let idx = self.managed.firstIndex(where: { $0.generation == generation }),
                          self.managed[idx].control.requestID == requestID else { return }
                    self.managed[idx].control.cancelPendingRequest()
                    self.managed[idx].actionNotice = "Request cancelled: trust, control permission or manifest changed."
                }
                return
            }
            switch action {
            case .start: start(manifest)
            case .stop: stop(manifest)
            }
            DispatchQueue.main.async {
                self?.refreshStatus(forcing: [generation])
                // Start the observation grace period only after the one-shot action
                // completes; a graceful stop itself may legitimately take seconds.
                DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                    guard let self, let current = self.managed.firstIndex(where: { $0.generation == generation }) else { return }
                    let currentGeneration = self.managed[current].generation
                    guard currentGeneration == generation,
                          self.managed[current].control.requestedAction == action else { return }
                    if let outcome = self.managed[current].control.timeOutPendingRequest(id: requestID) {
                        self.managed[current].actionNotice = outcome.message
                    }
                    self.refreshStatus(forcing: [generation])
                }
            }
        }
    }

    func importForAgent(at path: String) throws -> String {
        let id = try ManifestStore.importManifest(at: path)
        // Re-adding identical bytes must not reuse historical approval.
        defaults.set(nil, forKey: Self.trustKey(id))
        defaults.set(nil, forKey: Self.controlKey(id))
        defaults.set(false, forKey: Self.manifestWantedKey(id))
        reloadManaged()
        pickIfManual(id)
        return id
    }

    enum AgentEditError: Error { case unreadable, otherID }

    /// `services-hub edit <id> <file>` (#31): the editor's Save for an agent.
    /// Replaces exactly `generation` with the manifest in `path` through the
    /// editor's own replace (same id only; a new id is `add`). The new
    /// generation is untrusted and not opted in, like any CLI-written manifest
    /// (`trust <id> --yes`, then `control <id> on --yes`); the running
    /// predecessor is never restarted or stopped.
    func editForAgent(_ generation: ManifestGeneration, at path: String) throws {
        guard let data = PrivateFiles.boundedRead(path) else { throw AgentEditError.unreadable }
        let manifest = try JSONDecoder().decode(ServiceManifest.self, from: data)
        guard manifest.id == generation.id else { throw AgentEditError.otherID }
        try ManifestStore.replaceManifest(manifest, ifMatching: generation)
        defaults.set(nil, forKey: Self.trustKey(manifest.id))
        defaults.set(nil, forKey: Self.controlKey(manifest.id))
        defaults.set(false, forKey: Self.manifestWantedKey(manifest.id))
        reloadManaged()
    }

    enum AgentSecretError: Error { case stale, keychain }

    /// `services-hub secret <id> set|remove <NAME> --yes` (#31): the editor's
    /// "Secrets — NAME=value" field, one name at a time. The value goes to the
    /// Keychain only (never the manifest, a log or a reply); the manifest keeps
    /// just the name in `secret_env`, as the editor does. Replacing a name the
    /// manifest already lists leaves the manifest, trust and control alone.
    /// Listing or dropping a name changes the manifest bytes, so, like `edit`,
    /// the new generation is untrusted and not opted in (the person trusts it
    /// again). Returns whether the manifest changed.
    @discardableResult
    func secretForAgent(_ generation: ManifestGeneration, name: String, value: String?) throws -> Bool {
        let keychain = secretKeychain
        guard let row = managed.first(where: { $0.generation == generation }), ManifestStore.matches(generation) else {
            throw AgentSecretError.stale
        }
        var manifest = row.manifest
        let listed = manifest.secretEnv.contains(name)
        if let value {
            guard ServiceSecrets.set(id: manifest.id, name: name, value: value, keychain: keychain) else { throw AgentSecretError.keychain }
            if listed { return false }
            manifest.secretEnv = (manifest.secretEnv + [name]).sorted()
        } else {
            // Not listed: only an orphaned Keychain item can be left to remove.
            guard listed else { ServiceSecrets.delete(id: manifest.id, name: name, keychain: keychain); return false }
            manifest.secretEnv.removeAll { $0 == name }
        }
        do {
            try ManifestStore.replaceManifest(manifest, ifMatching: generation)
        } catch {
            // Nothing references the value we just stored: take it back.
            if value != nil { ServiceSecrets.delete(id: manifest.id, name: name, keychain: keychain) }
            throw AgentSecretError.stale
        }
        if value == nil { ServiceSecrets.delete(id: manifest.id, name: name, keychain: keychain) }
        defaults.set(nil, forKey: Self.trustKey(manifest.id))
        defaults.set(nil, forKey: Self.controlKey(manifest.id))
        defaults.set(false, forKey: Self.manifestWantedKey(manifest.id))
        reloadManaged()
        return true
    }

    /// "Add from file…": links the chosen manifest into services-enabled
    /// (`enableManifest`: no copy, no trust, no control, as before), then
    /// joins it to my list in Manual like every other addition. A failed add
    /// throws before anything is picked.
    func enableFromFile(at path: String) throws {
        let id = try ManifestStore.enableManifest(at: path)
        reloadManaged()
        if managed.contains(where: { $0.id == id }) { pickIfManual(id) }
    }

    // MARK: - Curation (rename / hide), display only

    /// Rows the dashboard and popover show: hidden ones only on request.
    var visibleManaged: [ManagedServiceState] {
        showHiddenServices ? managed : managed.filter { !$0.hidden }
    }

    var hiddenManagedCount: Int { managed.filter(\.hidden).count }

    /// Display-name override for a list item or a scan result; nil clears it.
    /// Never rewrites a manifest, so trust and control permission survive.
    @discardableResult
    func rename(_ target: CurationTarget, to name: String?) -> Bool {
        guard curation.rename(target, to: name) else { return false }
        applyCuration()
        return true
    }

    /// Hiding never stops, removes or un-monitors anything.
    func setHidden(_ target: CurationTarget, _ hide: Bool) {
        curation.setHidden(target, hide)
        applyCuration()
    }

    /// A star: the row moves to Favorites on top. Display only.
    /// A scan key whose row is already shown as a list item stars (or
    /// unstars) that item, and the star is kept on the item alone: any star
    /// left on a scan key that item stands for is cleared, so neither
    /// direction can leave a hidden duplicate.
    func setFavorite(_ target: CurationTarget, _ favorite: Bool) {
        let manifests = managed.map(\.manifest)
        let resolved = DiscoveryCuration.favoriteTarget(target, discovery: discoveryResults, manifests: manifests)
        curation.setFavorite(resolved, favorite)
        if resolved.kind == .item {
            let shownAs = DiscoveryCuration.displayedItemIDs(discovery: discoveryResults, manifests: manifests)
            for row in discoveryResults where shownAs[row.id] == resolved.key {
                if curation.isFavorite(.scan(row.id)) { curation.setFavorite(.scan(row.id), false) }
            }
        }
        applyCuration()
    }

    /// The automatic view (#28): list items and scan results by section,
    /// favorites on top. Hidden rows only with Show hidden.
    var automaticGroups: [AutomaticGroup] {
        AutomaticLayout.groups(automaticEntries, showHidden: showHiddenServices)
    }

    var automaticEntries: [AutomaticEntry] {
        DiscoveryCuration.automaticEntries(managed: managed.map { (manifest: $0.manifest, name: $0.name, hidden: $0.hidden) },
                                           discovery: curatedDiscovery, favorites: curation.favorites)
    }

    private func applyCuration() {
        let store = curation
        for idx in managed.indices {
            let target = CurationTarget.item(managed[idx].id)
            managed[idx].displayNameOverride = store.name(target)
            managed[idx].hidden = store.isHidden(target)
        }
        curationRevision += 1
        publishWidgetSnapshot()
    }

    /// Every scan result with the owner's names, hidden flags and whether it
    /// is already in the list (the sheet filters; the CLI reports).
    var curatedDiscovery: [CuratedDiscovery] {
        DiscoveryCuration.curate(discoveryResults, store: curation, manifests: managed.map(\.manifest))
    }

    // MARK: - Manual mode, my list and folders (#28 phase 2), display only

    func loadMyList() {
        switch myListStore.load() {
        case .absent: myList = MyList(); myListRefused = false
        case .list(let list): myList = list; myListRefused = false
        case .refused: myList = MyList(); myListRefused = true
        }
    }

    /// What the popover and window show. A refused list file shows Automatic.
    var viewMode: ViewMode { myListRefused ? .automatic : myList.mode }

    /// Reads the file, applies `change`, writes it atomically. The first
    /// write starts from every existing item (`MyList.seeded`). A file that
    /// is not ours is refused and left as it is.
    @discardableResult
    func changeMyList<T>(_ change: (inout MyList) throws -> T) throws -> T {
        var list: MyList
        switch myListStore.load() {
        case .absent: list = MyList.seeded(itemIDs: managed.map(\.id))
        case .list(let stored): list = stored
        case .refused:
            myList = MyList()
            myListRefused = true
            curationRevision += 1
            throw MyListError.refused
        }
        let result = try change(&list)
        try myListStore.save(list)
        myList = list
        myListRefused = false
        curationRevision += 1
        return result
    }

    func setViewMode(_ mode: ViewMode) throws { try changeMyList { $0.mode = mode } }

    /// The row a target is shown as: a scan key whose row is already a list
    /// item is that item (the same rule as favorites).
    func shownRef(_ target: CurationTarget) -> AutomaticEntry.Ref {
        let resolved = DiscoveryCuration.favoriteTarget(target, discovery: discoveryResults, manifests: managed.map(\.manifest))
        return resolved.kind == .item ? .item(resolved.key) : .scan(resolved.key)
    }

    /// Every stored pick that shows as `target`'s row.
    private func storedPicks(for target: CurationTarget, in list: MyList) -> [AutomaticEntry.Ref] {
        let given: AutomaticEntry.Ref = target.kind == .item ? .item(target.key) : .scan(target.key)
        let shown = shownRef(target)
        let aliases = DiscoveryCuration.displayedItemIDs(discovery: discoveryResults, manifests: managed.map(\.manifest))
        return list.storedRefs(given: given, shown: shown, aliases: aliases)
    }

    func isPicked(_ target: CurationTarget) -> Bool { !storedPicks(for: target, in: myList).isEmpty }

    /// Adds a row to my list (no folder: it sits in its automatic section).
    /// Returns false when it was already there.
    @discardableResult
    func pick(_ target: CurationTarget, folder: String? = nil) throws -> Bool {
        let ref = shownRef(target)
        let shown = automaticEntries.first { $0.ref == ref }
        return try changeMyList { (list: inout MyList) throws -> Bool in
            if !storedPicks(for: target, in: list).isEmpty { return false }
            return try list.pick(ref, name: shown?.name, section: shown?.section, folder: folder)
        }
    }

    func unpick(_ target: CurationTarget) throws {
        try changeMyList { (list: inout MyList) throws -> Void in
            let refs = storedPicks(for: target, in: list)
            guard !refs.isEmpty else { throw MyListError.notPicked }
            for ref in refs { try list.unpick(ref) }
        }
    }

    /// Into a folder, or back to its automatic section (nil).
    func move(_ target: CurationTarget, to folder: String?) throws {
        try changeMyList { (list: inout MyList) throws -> Void in
            let refs = storedPicks(for: target, in: list)
            guard !refs.isEmpty else { throw MyListError.notPicked }
            for ref in refs { try list.move(ref, to: folder) }
        }
    }

    // Non-throwing forms for the views: a refusal is explained in an alert.

    func setViewModeShowingErrors(_ mode: ViewMode) { runMyList { try setViewMode(mode) } }

    func setPicked(_ target: CurationTarget, _ picked: Bool) {
        runMyList {
            if picked { _ = try pick(target) } else { try unpick(target) }
        }
    }

    func moveShowingErrors(_ target: CurationTarget, to folder: String?) { runMyList { try move(target, to: folder) } }

    func createFolder(_ name: String) { runMyList { _ = try changeMyList { try $0.createFolder(name) } } }

    func renameFolder(_ folder: String, to name: String) { runMyList { _ = try changeMyList { try $0.renameFolder(folder, to: name) } } }

    func deleteFolder(_ folder: String) { runMyList { try changeMyList { try $0.deleteFolder(folder) } } }

    func moveFolder(_ folder: String, by offset: Int) { runMyList { _ = try changeMyList { try $0.moveFolder(folder, by: offset) } } }

    /// The pick a CLI value names: an enabled item, a scan key from the last
    /// scan, a pick that is in neither any more, or the old scan key of an
    /// item made from it (found without the row in the current scan, and
    /// while that item is switched off but still picked, #37).
    func pickTarget(_ value: String) -> CurationTarget? {
        switch myList.resolve(value, enabledItemIDs: Set(managed.map(\.id)), scanKeys: Set(discoveryResults.map(\.id))) {
        case .item(let key)?: return .item(key)
        case .scan(let key)?: return .scan(key)
        case nil: return nil
        }
    }

    /// The manual view's rows: every pick once, resolved against the
    /// automatic view; a pick found nowhere stays as a missing row.
    var manualEntries: [ManualEntry] {
        let store = curation
        let aliases = DiscoveryCuration.displayedItemIDs(discovery: discoveryResults, manifests: managed.map(\.manifest))
        return ManualLayout.entries(myList, automatic: automaticEntries, aliases: aliases,
                                    names: store.names, hidden: store.hidden, favorites: store.favorites)
    }

    var manualGroups: [AutomaticGroup] {
        ManualLayout.groups(manualEntries, folders: myList.folders, showHidden: showHiddenServices)
    }

    /// The groups the popover and window show in the current mode.
    var displayedGroups: [AutomaticGroup] { viewMode == .manual ? manualGroups : automaticGroups }

    var displayedHiddenCount: Int {
        viewMode == .manual ? manualEntries.filter(\.entry.hidden).count : automaticEntries.filter(\.hidden).count
    }

    /// Manual can pick an already-configured service even if discovery never
    /// finds it. Use resolved picks so a scan alias does not offer it twice.
    var unpickedConfiguredServices: [ManagedServiceState] {
        let picked = Set(manualEntries.map(\.entry.ref))
        return managed.filter { !picked.contains(.item($0.id)) }
    }

    /// Scan keys whose row (or the item it is shown as) is in my list.
    var pickedScanKeys: Set<String> {
        let picked = Set(manualEntries.map(\.entry.ref))
        let shownAs = DiscoveryCuration.displayedItemIDs(discovery: discoveryResults, manifests: managed.map(\.manifest))
        return Set(discoveryResults.compactMap { row in
            picked.contains(shownAs[row.id].map { .item($0) } ?? .scan(row.id)) ? row.id : nil
        })
    }

    /// A service added while Manual is on joins my list, so it never
    /// vanishes from view. Best effort: a refused list file changes nothing.
    private func pickIfManual(_ id: String) {
        guard viewMode == .manual else { return }
        _ = try? pick(.item(id))
    }

    /// For the views: runs a list change and explains a refusal in an alert.
    func runMyList(_ change: () throws -> Void) {
        do { try change() } catch { reportMyListError(error) }
    }

    func reportMyListError(_ error: Error) {
        let message: String
        switch error as? MyListError {
        case .invalidName?: message = String(localized: "Use a short plain name, up to 64 characters, not starting with “-”. “auto” is reserved.")
        case .folderExists?: message = String(localized: "A folder with that name already exists.")
        case .noSuchFolder?: message = String(localized: "That folder no longer exists.")
        case .folderNotEmpty?: message = String(localized: "Only an empty folder can be deleted. Move its items out first.")
        case .notPicked?: message = String(localized: "That row is not in your list.")
        case .tooMany?, .tooLarge?: message = String(localized: "Your list has reached its size limit.")
        case .refused?: message = String(localized: "my-list.json in the services folder was not written by this version of Services Hub. It was left unchanged; move it away to start a new list.")
        case nil: message = String(localized: "Couldn't save your list.")
        }
        presentError(String(localized: "Couldn't change your list"), message)
    }

    /// Open the shared discovery/My List sheet on the dashboard window,
    /// including when the button was clicked from the popover.
    func presentDiscovery() {
        openMainWindow?()
        dashboardShowsSettings = false
        presentingDiscovery = true
    }

    enum ScanAddError: LocalizedError {
        case unknownKey, nothingToWatch, alreadyInList
        var errorDescription: String? {
            switch self {
            case .unknownKey: return "That scan result is no longer available. Scan again."
            case .nothingToWatch: return "This entry has no port, launchd job or process name to watch."
            case .alreadyInList: return "It is already in your list."
            }
        }
    }

    /// Adds a scan result as a READ-ONLY monitored item. Control stays off; a
    /// launchd job can be opted in later through the existing consent flow, an
    /// observe-only item never. `trust` is the in-app click (the sheet showed
    /// exactly what it watches); `add --scan` never trusts (that is a separate
    /// `trust <id> --yes`).
    @discardableResult
    func addFromScan(_ key: String, trust: Bool) throws -> String {
        guard let item = discoveryResults.first(where: { $0.id == key }) else { throw ScanAddError.unknownKey }
        let name = curation.name(.scan(key)) ?? item.name
        guard let manifest = DiscoveryCuration.manifest(for: item, name: name) else { throw ScanAddError.nothingToWatch }
        guard !DiscoveryCuration.inList(item, manifests: managed.map(\.manifest), discovery: discoveryResults) else {
            throw ScanAddError.alreadyInList
        }
        let starred = curation.isFavorite(.scan(key))
        let result = try ManifestStore.writeManifest(manifest)
        // Re-adding identical bytes must not reuse historical approval or control.
        defaults.set(trust ? result.hash : nil, forKey: Self.trustKey(manifest.id))
        defaults.set(nil, forKey: Self.controlKey(manifest.id))
        defaults.set(false, forKey: Self.manifestWantedKey(manifest.id))
        reloadManaged()
        // The item replaces the scan row: a star on the row moves to it
        // (display only; the manifest bytes are untouched).
        if starred { setFavorite(.item(manifest.id), true) }
        // A picked row stays picked, in its folder, as the item (#28 phase 2).
        if myList.isPicked(.scan(key)) {
            _ = try? changeMyList { $0.replace(.scan(key), with: .item(manifest.id)) }
        }
        pickIfManual(manifest.id)
        return manifest.id
    }

    // MARK: - Read-only discovery

    /// The sheet's Scan button: one background scan unless one is running.
    func scanForServices() { refreshCoordinator.requestScan() }

    /// Runs the read-only scanner off the main thread; the last results stay
    /// on screen until the new ones arrive.
    private func performScan() {
        // The coordinator admits one scan at a time.
        discoveryInProgress = true
        refreshMachines()
        let scanner = discoveryScanner
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let results = scanner.scan()
            DispatchQueue.main.async {
                guard let self else { return }
                let now = Date()
                self.discoveryResults = results
                self.discoveryInProgress = false
                self.lastScanAt = now
                self.refreshCoordinator.scanFinished(at: now)
            }
        }
    }

    /// A scan the CLI ran on the socket worker.
    func applyScan(_ results: [DiscoveredService], at date: Date = Date()) {
        discoveryResults = results
        lastScanAt = date
        refreshCoordinator.noteScan(at: date)
    }

    // MARK: - Launch at Login

    @Published var launchAtLogin = LoginItem.isEnabled
    /// Set by the app delegate so any surface can open the dashboard window
    /// (the primary surface; the form sheet and Settings both live there).
    var openMainWindow: (() -> Void)?

    /// When true the dashboard shows the Settings pane instead of the service
    /// cards (there is no separate settings window).
    @Published var dashboardShowsSettings = false
    /// The Settings page on show (Display first).
    @Published var settingsPage: SettingsPage = .display

    /// Bring the dashboard forward showing Settings (Cmd+, / menu item).
    func openSettings() {
        openMainWindow?()
        dashboardShowsSettings = true
        refreshLoginItemStatus()
    }

    // MARK: - Dock and menu bar

    /// Independent "Show in Dock" / "Show in menu bar" (Settings › Appearance),
    /// including both off; the delegate applies the activation policy and
    /// status item live, without opening or closing the dashboard.
    @Published private(set) var presence = AppPresence.newInstall

    var showInDockBinding: Binding<Bool> {
        Binding(get: { [weak self] in self?.presence.showInDock ?? false },
                set: { [weak self] on in self?.updatePresence { $0.settingShowInDock(on) } })
    }

    var showInMenuBarBinding: Binding<Bool> {
        Binding(get: { [weak self] in self?.presence.showInMenuBar ?? true },
                set: { [weak self] on in self?.updatePresence { $0.settingShowInMenuBar(on) } })
    }

    func updatePresence(_ change: (AppPresence) -> AppPresence) {
        let next = change(presence)
        guard next != presence else { return }
        next.save(to: defaults)
        presence = next
    }

    var loginItemNeedsApproval: Bool { LoginItem.needsApproval }

    func refreshLoginItemStatus() {
        let enabled = LoginItem.isEnabled
        if launchAtLogin != enabled { launchAtLogin = enabled }
    }

    /// Toggle binding that drives `SMAppService` and re-derives from its resulting
    /// status, so a failed or approval-pending change snaps the switch back.
    var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { [weak self] in self?.launchAtLogin ?? false },
            set: { [weak self] newValue in
                let status = LoginItem.setEnabled(newValue)
                self?.launchAtLogin = (status == .enabled)
            }
        )
    }

    // MARK: - Settings from the CLI (#31)

    /// `services-hub quit`; set by the app delegate (the menu's Quit).
    var quitApp: (() -> Void)?

    /// The theme kit's and the menu-bar icon's keys (VisualTheme.defaultsKey,
    /// AccentChoice.defaultsKey, ThemePreferences.sweepDefaultsKey,
    /// MenuBarIconStyle.colouredDefaultsKey). Spelt out so this file needs no
    /// SwiftUI theme types; scripts/tests/test_control_wiring.py checks they match.
    static let themeKey = "visualTheme"
    static let accentKey = "accentColour"
    static let crtSweepKey = "crtSweepEnabled"
    static let colouredMenuBarIconKey = "ui.colouredMenuBarIcon"

    /// The value of one `ControlRequest.settingValues` setting, spelt as the
    /// command spells it, read the way the app's own control reads it.
    func settingValue(_ name: String) -> String? {
        func onOff(_ on: Bool) -> String { on ? "on" : "off" }
        switch name {
        case "auto-refresh": return autoRefresh.rawValue
        case "theme": return defaults.string(forKey: Self.themeKey) == "standard" ? "standard" : "retro"
        case "accent": return defaults.string(forKey: Self.accentKey) == "system" ? "system" : "app"
        case "crt-sweep": return onOff(defaults.object(forKey: Self.crtSweepKey) as? Bool ?? true)
        case "menu-bar-icon-colour": return onOff(defaults.object(forKey: Self.colouredMenuBarIconKey) as? Bool ?? true)
        case "show-in-dock": return onOff(presence.showInDock)
        case "show-in-menu-bar": return onOff(presence.showInMenuBar)
        case "show-system": return onOff(showSystemDiscovery)
        case "launch-at-login":
            refreshLoginItemStatus()
            return onOff(launchAtLogin)
        default: return nil
        }
    }

    /// `services-hub settings <setting> <value>`: the same change the
    /// Settings control makes (the theme pickers' defaults, the presence and
    /// login-item bindings, the published switches), so the app follows live.
    @discardableResult
    func applySetting(_ name: String, _ value: String) -> Bool {
        guard ControlRequest.settingAllows(name, value) else { return false }
        let on = value == "on"
        switch name {
        case "auto-refresh":
            guard let choice = AutoRefresh(rawValue: value) else { return false }
            autoRefresh = choice
        case "theme": defaults.set(value, forKey: Self.themeKey)
        case "accent": defaults.set(value, forKey: Self.accentKey)
        case "crt-sweep": defaults.set(on, forKey: Self.crtSweepKey)
        case "menu-bar-icon-colour": defaults.set(on, forKey: Self.colouredMenuBarIconKey)
        case "show-in-dock": showInDockBinding.wrappedValue = on
        case "show-in-menu-bar": showInMenuBarBinding.wrappedValue = on
        case "show-system": showSystemDiscovery = on
        case "launch-at-login": launchAtLoginBinding.wrappedValue = on
        default: return false
        }
        return true
    }

    // MARK: - Authoring (form-driven add / edit / duplicate / delete)

    @Published var presentingForm = false
    /// The draft shown by the form sheet. Retained here so the sheet's
    /// @ObservedObject stays alive for the lifetime of the presentation.
    var formModel: ServiceFormModel?

    func presentNewService() {
        formModel = ServiceFormModel()
        presentForm()
    }

    func editService(_ generation: ManifestGeneration) {
        guard let s = managed.first(where: { $0.generation == generation }) else { return }
        formModel = ServiceFormModel(editing: s.manifest, generation: generation)
        presentForm()
    }

    func duplicateService(_ generation: ManifestGeneration) {
        guard let s = managed.first(where: { $0.generation == generation }) else { return }
        formModel = ServiceFormModel(duplicating: s.manifest)
        presentForm()
    }

    /// The form sheet lives on the main window (window-first): opening it from
    /// the transient popover first brings the window forward, then presents.
    private func presentForm() {
        openMainWindow?()
        dashboardShowsSettings = false
        presentingForm = true
    }

    /// Persist and trust reviewed form bytes. The new generation never inherits
    /// control permission or restarts/stops the predecessor's process.
    func saveFromForm(_ model: ServiceFormModel) {
        let manifest = model.build()
        reconcileSupervisedIntent()

        do {
            let result: (sourcePath: String, hash: String)
            if let generation = model.originalGeneration {
                result = try ManifestStore.replaceManifest(manifest, ifMatching: generation)
                if generation.id != manifest.id {
                    ServiceSecrets.migrate(from: generation.id, to: manifest.id)
                }
            } else {
                result = try ManifestStore.writeManifest(manifest)
            }
            // Persist entered secrets to the Keychain (never to the manifest file);
            // an empty value removes one.
            for entry in model.secretEntries {
                if entry.value.isEmpty {
                    ServiceSecrets.delete(id: manifest.id, name: entry.name)
                } else {
                    ServiceSecrets.set(id: manifest.id, name: entry.name, value: entry.value)
                }
            }
            // Auto-trust this exact content (no re-prompt for the user's own save).
            defaults.set(result.hash, forKey: Self.trustKey(manifest.id))
            reloadManaged()
            // My list follows the item (#28 phase 2): a new id keeps the pick
            // and its folder; a new service joins the list in Manual.
            if let old = model.originalGeneration?.id, old != manifest.id, myList.isPicked(.item(old)) {
                _ = try? changeMyList { $0.replace(.item(old), with: .item(manifest.id)) }
            } else if model.originalGeneration == nil {
                pickIfManual(manifest.id)
            }
            // Editing publishes a new generation: control must be opted into again.
        } catch {
            presentError(String(localized: "Couldn't save service"), String(localized: String.LocalizationValue(error.localizedDescription)))
            return
        }
        formModel = nil
        presentingForm = false
    }

    func deleteService(_ generation: ManifestGeneration, stopProcess: Bool) {
        guard let idx = managed.firstIndex(where: { $0.generation == generation }) else { return }
        let s = managed[idx]
        // Removal must not turn an unreviewed manifest into a process-control or
        // arbitrary switch-file write capability. Remove Only remains available.
        guard !stopProcess || Self.authorized(s, defaults: defaults) else { return }
        let manifest = s.manifest
        if stopProcess {
            if s.mode == .supervised {
                defaults.set(false, forKey: Self.manifestWantedKey(s.id))
            }
            // Keep PID/runtime metadata available until the synchronous stop has
            // finished; deleting first can make a pidfile-only service impossible to
            // locate and leave it running after “Stop & Remove”. Hide this exact row
            // immediately so a second UI action cannot race the queued stop.
            pendingRemovals.insert(generation)
            var remaining = managed
            remaining.remove(at: idx)
            reconcileManaged(remaining)
            let stop = stopService
            let defaults = self.defaults
            serviceQueue.async { [weak self] in
                if Self.authorized(s, defaults: defaults) { stop(manifest) }
                DispatchQueue.main.async {
                    // A same-id successor may already exist. Delete only the captured
                    // predecessor objects; id-scoped trust/secrets/runtime metadata may
                    // now belong to that successor and are not generation-addressable.
                    ManifestStore.deleteManifest(ifMatching: generation)
                    self?.pendingRemovals.remove(generation)
                    self?.reloadManaged()
                }
            }
            return
        }
        ManifestStore.deleteManifest(ifMatching: generation)
        reloadManaged()
    }

    private func presentError(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }
}

/// The Settings pages, Visualizer-style: a directory on the left, the page on
/// the right.
enum SettingsPage: String, CaseIterable, Identifiable {
    // Suite order: Appearance, everyday tools, setup, Agents, About.
    case display, discovery, machines, general, agents, about
    var id: String { rawValue }

    var title: String {
        switch self {
        case .display: return String(localized: "Appearance")
        case .discovery: return String(localized: "Discovery")
        case .machines: return String(localized: "Machines")
        case .agents: return String(localized: "Agents")
        case .general: return String(localized: "General")
        case .about: return String(localized: "About")
        }
    }

    var detail: String {
        switch self {
        case .display: return String(localized: "Theme, accent colour, menu-bar icon, Dock and CRT sweep")
        case .discovery: return String(localized: "What Scan shows and the items you hid")
        case .machines: return String(localized: "Other computers whose services this Mac shows")
        case .agents: return String(localized: "The command-line tool and a line to give your agent")
        case .general: return String(localized: "Login and the services folder")
        case .about: return String(localized: "What Services Hub is")
        }
    }

    var icon: String {
        switch self {
        case .display: return "rectangle.3.group"
        case .discovery: return "dot.radiowaves.left.and.right"
        case .machines: return "desktopcomputer"
        case .agents: return "terminal"
        case .general: return "gearshape"
        case .about: return "info.circle"
        }
    }
}

/// Per-row view state for a manifest-driven service. Equatable so an
/// unchanged poll publishes nothing; per-probe bookkeeping (time of the last
/// probe, held misses) lives in `ServicesAppState.probeRecords` instead.
struct ManagedServiceState: Identifiable, Equatable {
    let manifest: ServiceManifest
    let sourcePath: String
    let contentHash: String
    let filesystemIdentity: String
    var control: CooperativeServiceState
    /// Persistent intent (supervised mode only); always false for cooperative rows.
    var wanted: Bool
    var actionNotice: String?
    var fault: String?
    /// Trust-on-first-use: false until the user approves this exact file content.
    /// Untrusted services are shown (so you can review the command) but never run.
    var trusted: Bool
    var controlAllowed: Bool = false
    var canControl: Bool { trusted && controlAllowed }
    var portInUseByOther = false
    /// The owner's display name (curation); the manifest is never rewritten.
    var displayNameOverride: String? = nil
    /// Hidden from the dashboard, popover and widget; still monitored.
    var hidden = false
    /// Only an item with a control channel needs the trust review; an
    /// observe-only item can never run anything.
    var needsReview: Bool { !trusted && manifest.hasControlChannel }
    /// The one name that may cross the CLI boundary: the owner's display
    /// name, withheld (nil) when it looks like a credential.
    var exportedName: String? { ControlSafety.safeLabel(name) ? name : nil }
    var controlChannel: String { manifest.controlChannel }

    var generation: ManifestGeneration {
        ManifestGeneration(
            id: manifest.id,
            sourcePath: sourcePath,
            contentHash: contentHash,
            filesystemIdentity: filesystemIdentity
        )
    }
    var id: String { manifest.id }
    var name: String { displayNameOverride ?? manifest.name }
    var mode: ServiceMode { manifest.resolvedMode }
    var running: Bool { control.running }
    var subtitle: String { manifest.subtitle }
    var kind: ServiceKind { manifest.kind }
    /// What will actually run — shown to the user before they trust it.
    var commandPreview: String {
        if manifest.observe != nil { return "nothing — watched read-only" }
        if let sw = manifest.switchControl { return "switch — writes \(sw.stateFile)" }
        if let job = manifest.launchd { return "launchd job \(job.label)" }
        return ([manifest.command] + manifest.args).joined(separator: " ")
    }
}
