#!/bin/bash
# Fast cooperative-control contract tests. Does not launch the app or touch live services.
set -euo pipefail
cd "$(dirname "$0")/.."

# The control socket rejects symlinked parents (e.g. /var -> /private/var) by design,
# so tests must run from a canonical scratch path.
TMPDIR="$(cd "${TMPDIR:-/tmp}" && pwd -P)"; export TMPDIR
# Each invocation owns only its own scratch; concurrent worktrees must not
# delete one another's binaries, manifests or running fixture state.
SCRATCH="$(mktemp -d "$TMPDIR/services-hub-cooperative-tests.XXXXXXXX")"
trap 'rm -rf "$SCRATCH"' EXIT

# Fixture bundle: real system language selection and English fallback, including
# integer/string interpolation. No real app or services are launched.
FIXTURE="$SCRATCH/LocalizationFixture.app/Contents"
mkdir -p "$FIXTURE/MacOS" "$FIXTURE/Resources"
cp Info-Services.plist "$FIXTURE/Info.plist"
cp -R Sources/ServicesHub/Localizations/*.lproj "$FIXTURE/Resources/"
xcrun swiftc -parse-as-library Tests/LocalizationTests.swift -o "$FIXTURE/MacOS/localization-tests"
for language in fr fr-FR fr-CH; do
  "$FIXTURE/MacOS/localization-tests" fr -AppleLanguages "($language)"
done
for language in en de ja; do
  "$FIXTURE/MacOS/localization-tests" en -AppleLanguages "($language)"
done

xcrun swiftc \
  Sources/ServicesHub/CooperativeServiceState.swift \
  Sources/ServicesHub/Diagnostics.swift \
  Sources/ServicesHub/WidgetSharedStore.swift \
  Sources/ServicesHub/Paths.swift \
  Sources/ServicesHub/ServiceManifest.swift \
  Sources/ServicesHub/HermesGatewayState.swift \
  Sources/ServicesHub/ServiceBrowserAddress.swift \
  Sources/ServicesHub/ServiceProcesses.swift \
  Sources/ServicesHub/ProcessSnapshot.swift \
  Sources/ServicesHub/HealthProbeHold.swift \
  Sources/ServicesHub/ServiceDiscovery.swift \
  Sources/ServicesHub/ServiceSections.swift \
  Sources/ServicesHub/WebPageProbe.swift \
  Tests/SecretSafetyTests.swift \
  -framework Network -framework Security \
  -o "$SCRATCH/secret-safety-tests"
SERVICES_HUB_HOME_DIRECTORY="$SCRATCH/home" "$SCRATCH/secret-safety-tests"

xcrun swiftc \
  Sources/ServicesHub/CooperativeServiceState.swift \
  Sources/ServicesHub/Diagnostics.swift \
  Sources/ServicesHub/WidgetSharedStore.swift \
  Sources/ServicesHub/Paths.swift \
  Sources/ServicesHub/ServiceManifest.swift \
  Sources/ServicesHub/HermesGatewayState.swift \
  Sources/ServicesHub/ServiceBrowserAddress.swift \
  Sources/ServicesHub/ServiceProcesses.swift \
  Sources/ServicesHub/ProcessSnapshot.swift \
  Sources/ServicesHub/HealthProbeHold.swift \
  Sources/ServicesHub/ServiceDiscovery.swift \
  Sources/ServicesHub/ServiceSections.swift \
  Sources/ServicesHub/WebPageProbe.swift \
  Tests/ServiceLogTests.swift \
  -framework Network -framework Security \
  -o "$SCRATCH/service-log-tests"
SERVICES_HUB_HOME_DIRECTORY="$SCRATCH/log-home" "$SCRATCH/service-log-tests"

xcrun swiftc tools/ShotDefaults.swift Tests/ShotDefaultsTests.swift -o "$SCRATCH/shot-defaults-tests"
"$SCRATCH/shot-defaults-tests"

xcrun swiftc \
  Sources/ServicesHub/CooperativeServiceState.swift \
  Tests/CooperativeControlTests.swift \
  -o "$SCRATCH/cooperative-control-tests"
"$SCRATCH/cooperative-control-tests"

xcrun swiftc \
  Sources/ServicesHub/WidgetSharedStore.swift \
  Tests/WidgetCompatibilityTests.swift \
  -o "$SCRATCH/widget-compatibility-tests"
"$SCRATCH/widget-compatibility-tests"

xcrun swiftc \
  Sources/ServicesHub/CooperativeServiceState.swift \
  Sources/ServicesHub/Diagnostics.swift \
  Sources/ServicesHub/WidgetSharedStore.swift \
  Sources/ServicesHub/Paths.swift \
  Sources/ServicesHub/ServiceManifest.swift \
  Sources/ServicesHub/HermesGatewayState.swift \
  Sources/ServicesHub/ServiceBrowserAddress.swift \
  Sources/ServicesHub/ServiceProcesses.swift \
  Sources/ServicesHub/ProcessSnapshot.swift \
  Sources/ServicesHub/HealthProbeHold.swift \
  Sources/ServicesHub/ServiceDiscovery.swift \
  Sources/ServicesHub/ServiceSections.swift \
  Sources/ServicesHub/WebPageProbe.swift \
  Tests/ManifestCompatibilityTests.swift \
  -framework Network \
  -framework Security \
  -o "$SCRATCH/manifest-compatibility-tests"
SERVICES_HUB_HOME_DIRECTORY="$SCRATCH/home" "$SCRATCH/manifest-compatibility-tests"

# pgrep checks in a status round read one own-user process snapshot and
# launch /usr/bin/pgrep only for a pattern it does not match (#20). Spawns
# its own fixtures and runs pgrep, including one `pgrep -U` per own-user
# process for the whole-table parity check.
xcrun swiftc \
  Sources/ServicesHub/CooperativeServiceState.swift \
  Sources/ServicesHub/Diagnostics.swift \
  Sources/ServicesHub/WidgetSharedStore.swift \
  Sources/ServicesHub/Paths.swift \
  Sources/ServicesHub/ServiceManifest.swift \
  Sources/ServicesHub/HermesGatewayState.swift \
  Sources/ServicesHub/ServiceBrowserAddress.swift \
  Sources/ServicesHub/ServiceProcesses.swift \
  Sources/ServicesHub/ProcessSnapshot.swift \
  Sources/ServicesHub/HealthProbeHold.swift \
  Sources/ServicesHub/ServiceDiscovery.swift \
  Sources/ServicesHub/ServiceSections.swift \
  Sources/ServicesHub/WebPageProbe.swift \
  Tests/ProcessSnapshotTests.swift \
  -framework Network \
  -framework Security \
  -o "$SCRATCH/process-snapshot-tests"
SERVICES_HUB_HOME_DIRECTORY="$SCRATCH/home" "$SCRATCH/process-snapshot-tests"

xcrun swiftc \
  Sources/ServicesHub/CooperativeServiceState.swift \
  Sources/ServicesHub/Diagnostics.swift \
  Sources/ServicesHub/WidgetSharedStore.swift \
  Sources/ServicesHub/Paths.swift \
  Sources/ServicesHub/ServiceManifest.swift \
  Sources/ServicesHub/HermesGatewayState.swift \
  Sources/ServicesHub/ServiceBrowserAddress.swift \
  Sources/ServicesHub/ServiceProcesses.swift \
  Sources/ServicesHub/ProcessSnapshot.swift \
  Sources/ServicesHub/HealthProbeHold.swift \
  Sources/ServicesHub/ServiceDiscovery.swift \
  Sources/ServicesHub/ServiceSections.swift \
  Sources/ServicesHub/WebPageProbe.swift \
  Tests/ServiceModeTests.swift \
  -framework Network \
  -framework Security \
  -o "$SCRATCH/service-mode-tests"
SERVICES_HUB_HOME_DIRECTORY="$SCRATCH/home" "$SCRATCH/service-mode-tests"

xcrun swiftc \
  Sources/ServicesHub/CooperativeServiceState.swift \
  Sources/ServicesHub/Diagnostics.swift \
  Sources/ServicesHub/WidgetSharedStore.swift \
  Sources/ServicesHub/Paths.swift \
  Sources/ServicesHub/ServiceManifest.swift \
  Sources/ServicesHub/HermesGatewayState.swift \
  Sources/ServicesHub/ServiceBrowserAddress.swift \
  Sources/ServicesHub/ServiceProcesses.swift \
  Sources/ServicesHub/ProcessSnapshot.swift \
  Sources/ServicesHub/HealthProbeHold.swift \
  Sources/ServicesHub/ServiceDiscovery.swift \
  Sources/ServicesHub/ServiceSections.swift \
  Sources/ServicesHub/WebPageProbe.swift \
  Tests/SwitchRuntimeTests.swift \
  -framework Network \
  -framework Security \
  -o "$SCRATCH/switch-runtime-tests"
SERVICES_HUB_HOME_DIRECTORY="$SCRATCH/home" "$SCRATCH/switch-runtime-tests"

# #27: Hermes agent rows from the gateway state file. The state-file policy,
# its cache and the legacy pgrep mapping (pure, fixtures in its own temporary
# folder), then the real manifest decode and status probe: no pgrep, no
# process snapshot, one read for nine rows. Never reads the real ~/.hermes.
xcrun swiftc -parse-as-library \
  Sources/ServicesHub/HermesGatewayState.swift \
  Tests/HermesGatewayStateTests.swift \
  -o "$SCRATCH/hermes-gateway-state-tests"
"$SCRATCH/hermes-gateway-state-tests"

xcrun swiftc \
  Sources/ServicesHub/CooperativeServiceState.swift \
  Sources/ServicesHub/Diagnostics.swift \
  Sources/ServicesHub/WidgetSharedStore.swift \
  Sources/ServicesHub/Paths.swift \
  Sources/ServicesHub/ServiceManifest.swift \
  Sources/ServicesHub/HermesGatewayState.swift \
  Sources/ServicesHub/ServiceBrowserAddress.swift \
  Sources/ServicesHub/ServiceProcesses.swift \
  Sources/ServicesHub/ProcessSnapshot.swift \
  Sources/ServicesHub/HealthProbeHold.swift \
  Sources/ServicesHub/ServiceDiscovery.swift \
  Sources/ServicesHub/ServiceSections.swift \
  Sources/ServicesHub/WebPageProbe.swift \
  Sources/ServicesHub/HealthProbeSchedule.swift \
  Sources/ServicesHub/ServiceFormModel.swift \
  Tests/HermesProfileHealthTests.swift \
  -framework Network -framework Security -framework SwiftUI \
  -o "$SCRATCH/hermes-profile-health-tests"
SERVICES_HUB_HOME_DIRECTORY="$SCRATCH/hermes-home" "$SCRATCH/hermes-profile-health-tests"

# One slow probe never shows a live item Stopped; a closed port still does (pure policy).
xcrun swiftc \
  Sources/ServicesHub/HealthProbeHold.swift \
  Tests/HealthProbeHoldTests.swift \
  -o "$SCRATCH/health-probe-hold-tests"
"$SCRATCH/health-probe-hold-tests"

# Health checks follow interval_seconds, not every status tick (pure scheduler).
xcrun swiftc \
  Sources/ServicesHub/CooperativeServiceState.swift \
  Sources/ServicesHub/Diagnostics.swift \
  Sources/ServicesHub/WidgetSharedStore.swift \
  Sources/ServicesHub/Paths.swift \
  Sources/ServicesHub/ServiceManifest.swift \
  Sources/ServicesHub/HermesGatewayState.swift \
  Sources/ServicesHub/ServiceBrowserAddress.swift \
  Sources/ServicesHub/ServiceProcesses.swift \
  Sources/ServicesHub/ProcessSnapshot.swift \
  Sources/ServicesHub/HealthProbeHold.swift \
  Sources/ServicesHub/ServiceDiscovery.swift \
  Sources/ServicesHub/ServiceSections.swift \
  Sources/ServicesHub/WebPageProbe.swift \
  Sources/ServicesHub/HealthProbeSchedule.swift \
  Tests/HealthProbeScheduleTests.swift \
  -framework Network \
  -framework Security \
  -o "$SCRATCH/health-probe-schedule-tests"
SERVICES_HUB_HOME_DIRECTORY="$SCRATCH/home" "$SCRATCH/health-probe-schedule-tests"

xcrun swiftc \
  Sources/ServicesHub/CooperativeServiceState.swift \
  Sources/ServicesHub/Diagnostics.swift \
  Sources/ServicesHub/WidgetSharedStore.swift \
  Sources/ServicesHub/Paths.swift \
  Sources/ServicesHub/ServiceManifest.swift \
  Sources/ServicesHub/HermesGatewayState.swift \
  Sources/ServicesHub/ServiceBrowserAddress.swift \
  Sources/ServicesHub/ServiceProcesses.swift \
  Sources/ServicesHub/ProcessSnapshot.swift \
  Sources/ServicesHub/HealthProbeHold.swift \
  Sources/ServicesHub/ServiceDiscovery.swift \
  Sources/ServicesHub/ServiceSections.swift \
  Sources/ServicesHub/WebPageProbe.swift \
  Sources/ServicesHub/ServiceFormModel.swift \
  Sources/ServicesHub/ServiceCuration.swift \
  Sources/ServicesHub/MyList.swift \
  Sources/ServicesHub/ServicesAppState.swift \
  Sources/ServicesHub/HealthProbeSchedule.swift \
  Sources/ServicesHub/RefreshCoordinator.swift \
  Sources/ServicesHub/AppPresence.swift \
  Sources/ServicesHub/ControlProtocol.swift \
  Sources/ServicesHub/ControlSnapshot.swift \
  Sources/ServicesHub/ControlSocket.swift \
  Sources/ServicesHub/ControlSocketServer.swift \
  Sources/ServicesHub/ControlMainActorBridge.swift \
  Sources/ServicesHub/ServicesHubCommandHandler.swift \
  Sources/ServicesHub/PeerScan.swift \
  Sources/ServicesHub/PeerHTTP.swift \
  Sources/ServicesHub/MachineStore.swift \
  Sources/ServicesHub/RemoteMachines.swift \
  Sources/ServicesHub/PairedMachines.swift \
  Tests/AppStateLifecycleTests.swift \
  -framework Network -framework Security -framework SwiftUI -framework WidgetKit \
  -o "$SCRATCH/app-state-lifecycle-tests"
# CLI: only protocol/path DTOs (and the ~/.local/bin link rule) link into the
# client, never the runtime.
xcrun swiftc \
  Sources/ServicesHub/ControlProtocol.swift \
  Sources/ServicesHub/ControlSocket.swift \
  Sources/ServicesHub/Paths.swift \
  Sources/ServicesHub/WidgetSharedStore.swift \
  Sources/ServicesHub/CLILink.swift \
  Sources/ServicesHubCLI/main.swift \
  -o "$SCRATCH/services-hub"
SERVICES_HUB_HOME_DIRECTORY="$SCRATCH/state-home" "$SCRATCH/app-state-lifecycle-tests" "$SCRATCH/services-hub"

# Real CLI/socket and vnode notifications, no GUI or live settings. The default
# control socket path must fit in sockaddr_un, independently of TMPDIR length.
REMOVAL_HOME="$(mktemp -d /private/tmp/sh-menu.XXXXXXXX)"
trap 'rm -rf "$SCRATCH" "$REMOVAL_HOME"' EXIT
for path in menu-actions remove-only stop-and-remove cli unlink target; do
  mkdir -m 700 "$REMOVAL_HOME/$path"
  env -u SERVICES_HUB_CONTROL_SOCKET SERVICES_HUB_HOME_DIRECTORY="$REMOVAL_HOME/$path" \
    "$SCRATCH/app-state-lifecycle-tests" "$SCRATCH/services-hub" "$path"
done

# Open in Browser address policy and lossless optional manifest/form field.
xcrun swiftc \
  Sources/ServicesHub/CooperativeServiceState.swift \
  Sources/ServicesHub/Diagnostics.swift \
  Sources/ServicesHub/WidgetSharedStore.swift \
  Sources/ServicesHub/Paths.swift \
  Sources/ServicesHub/ServiceManifest.swift \
  Sources/ServicesHub/HermesGatewayState.swift \
  Sources/ServicesHub/ServiceBrowserAddress.swift \
  Sources/ServicesHub/ServiceProcesses.swift \
  Sources/ServicesHub/ProcessSnapshot.swift \
  Sources/ServicesHub/HealthProbeHold.swift \
  Sources/ServicesHub/ServiceDiscovery.swift \
  Sources/ServicesHub/ServiceSections.swift \
  Sources/ServicesHub/WebPageProbe.swift \
  Sources/ServicesHub/ServiceFormModel.swift \
  Tests/ServiceBrowserTests.swift \
  -framework Network -framework Security -framework SwiftUI \
  -o "$SCRATCH/service-browser-tests"
SERVICES_HUB_HOME_DIRECTORY="$SCRATCH/browser-home" "$SCRATCH/service-browser-tests"

python3 Tests/test_cooperative_wiring.py

# Scan → read-only item, observe-only/launchd-check decode fences, rename/hide.
xcrun swiftc \
  Sources/ServicesHub/CooperativeServiceState.swift \
  Sources/ServicesHub/Diagnostics.swift \
  Sources/ServicesHub/WidgetSharedStore.swift \
  Sources/ServicesHub/Paths.swift \
  Sources/ServicesHub/ServiceManifest.swift \
  Sources/ServicesHub/HermesGatewayState.swift \
  Sources/ServicesHub/ServiceBrowserAddress.swift \
  Sources/ServicesHub/ServiceProcesses.swift \
  Sources/ServicesHub/ProcessSnapshot.swift \
  Sources/ServicesHub/HealthProbeHold.swift \
  Sources/ServicesHub/ServiceDiscovery.swift \
  Sources/ServicesHub/ServiceSections.swift \
  Sources/ServicesHub/WebPageProbe.swift \
  Sources/ServicesHub/ServiceCuration.swift \
  Sources/ServicesHub/ControlProtocol.swift \
  Tests/ThrowawayDefaults.swift \
  Tests/CurationTests.swift \
  -framework Network -framework Security \
  -o "$SCRATCH/curation-tests"
SERVICES_HUB_HOME_DIRECTORY="$SCRATCH/home" "$SCRATCH/curation-tests"

# Appearance settings through the vendored tic-tools theme kit (throwaway
# defaults suites only).
xcrun swiftc -module-name ThemeSettingsTests \
  Sources/TicToolsTheme/*.swift \
  Tests/ThrowawayDefaults.swift \
  Tests/ThemeSettingsTests.swift \
  -o "$SCRATCH/theme-settings-tests"
"$SCRATCH/theme-settings-tests"

# #42: throwaway preferences suites live in the helper's own temporary
# folder and leave no file in ~/Library/Preferences, also 20 s after a
# child process ended (the cfprefsd race). Takes about 20 s.
xcrun swiftc \
  Tests/ThrowawayDefaults.swift \
  Tests/ThrowawayDefaultsTests.swift \
  -o "$SCRATCH/throwaway-defaults-tests"
"$SCRATCH/throwaway-defaults-tests"

# Retro backdrop radii scale on small popovers, large surfaces and Standard
# pixel-identical (visualizer #118). Offscreen renders of synthetic views.
xcrun swiftc -module-name BackdropScaleTests \
  Sources/TicToolsTheme/*.swift \
  Tests/BackdropScaleTests.swift \
  -o "$SCRATCH/backdrop-scale-tests"
"$SCRATCH/backdrop-scale-tests"

# #28: section rules, the dashboard check (fixtures and loopback listeners
# this test owns), the automatic layout and refresh-on-open/idle policy on a
# fake clock. Pure: no scan, launchctl, lsof or app.
xcrun swiftc \
  Sources/ServicesHub/ServiceSections.swift \
  Sources/ServicesHub/WebPageProbe.swift \
  Sources/ServicesHub/RefreshCoordinator.swift \
  Tests/AutomaticSectionsTests.swift \
  -o "$SCRATCH/automatic-sections-tests"
"$SCRATCH/automatic-sections-tests"

# #28 phase 2: manual mode's list model, layout and my-list.json store
# (round trip, relaunch, foreign files refused and left byte-identical).
# Pure: its own scratch folder only.
xcrun swiftc \
  Sources/ServicesHub/ServiceSections.swift \
  Sources/ServicesHub/ControlProtocol.swift \
  Sources/ServicesHub/MyList.swift \
  Tests/MyListTests.swift \
  -o "$SCRATCH/my-list-tests"
"$SCRATCH/my-list-tests"

xcrun swiftc \
  Sources/ServicesHub/Paths.swift \
  Sources/ServicesHub/WidgetSharedStore.swift \
  Tests/IsolatedPathsTests.swift \
  -o "$SCRATCH/isolated-paths-tests"
SERVICES_HUB_HOME_DIRECTORY="$SCRATCH/home" "$SCRATCH/isolated-paths-tests"

xcrun swiftc \
  Sources/ServicesHub/ServiceDiscovery.swift \
  Sources/ServicesHub/ServiceSections.swift \
  Sources/ServicesHub/WebPageProbe.swift \
  Tests/ServiceDiscoveryTests.swift \
  -o "$SCRATCH/service-discovery-tests"
"$SCRATCH/service-discovery-tests"

xcrun swiftc Sources/ServicesHub/ServiceDiscovery.swift \
  Sources/ServicesHub/ServiceSections.swift Sources/ServicesHub/WebPageProbe.swift \
  Sources/ServicesHub/ServicesHubDiscoveryBridge.swift -o "$SCRATCH/discovery-bridge-tests"
SERVICES_HUB_HOME_DIRECTORY="$SCRATCH/home" python3 - "$SCRATCH/discovery-bridge-tests" <<'PY'
import json
import subprocess
import sys

# Invalid requests only: never invoke live discovery or real services.
for payload in (b"x" * 4097, b"{"):
    process = subprocess.Popen([sys.argv[1]], stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        process.stdin.write(payload)
        process.stdin.flush()  # Deliberately keep stdin open.
        process.wait(timeout=3)
        assert process.returncode == 64
        assert json.loads(process.stdout.read())["error"] == "invalid_request"
    finally:
        if process.poll() is None:
            process.kill()
        process.communicate()
print("DiscoveryBridgeInputTests: PASS (overflow and idle-pipe deadline)")
PY

PYTHONDONTWRITEBYTECODE=1 python3 Tests/test_control_cli.py "$SCRATCH/services-hub"

xcrun swiftc \
  Sources/ServicesHub/ControlProtocol.swift \
  Sources/ServicesHub/ControlSnapshot.swift \
  Tests/ControlProtocolTests.swift \
  -o "$SCRATCH/control-protocol-tests"
"$SCRATCH/control-protocol-tests"

xcrun swiftc \
  Sources/ServicesHub/ControlProtocol.swift \
  Sources/ServicesHub/ControlSnapshot.swift \
  Sources/ServicesHub/ControlSocket.swift \
  Sources/ServicesHub/ControlSocketServer.swift \
  Tests/ControlSocketTests.swift \
  -o "$SCRATCH/control-socket-tests"
"$SCRATCH/control-socket-tests" "$SCRATCH/services-hub"

# Show in Dock / Show in menu bar: independent, both off, defaults, legacy migration
# (in-memory defaults only; nothing written to ~/Library/Preferences).
xcrun swiftc \
  Sources/ServicesHub/AppPresence.swift \
  Tests/AppPresenceTests.swift \
  -o "$SCRATCH/app-presence-tests"
"$SCRATCH/app-presence-tests"

# #31: the ~/.local/bin/services-hub link (free, ours, other copy, foreign
# file/links, removal memory) against temporary homes and fake bundles only.
xcrun swiftc -module-name CLILinkTests \
  Sources/ServicesHub/CLILink.swift \
  Sources/ServicesHub/ControlProtocol.swift \
  Tests/CLILinkTests.swift \
  -o "$SCRATCH/cli-link-tests"
"$SCRATCH/cli-link-tests"

# Settings › Agents: one complete, pasteable agent instruction.
xcrun swiftc \
  Sources/ServicesHub/AgentInstruction.swift \
  Tests/AgentInstructionTests.swift \
  -o "$SCRATCH/agent-instruction-tests"
"$SCRATCH/agent-instruction-tests"

# Menu-bar popover closes on outside clicks / other tic-tools panels (seams only).
xcrun swiftc \
  Sources/ServicesHub/MenuBarPanelCoordinator.swift \
  Tests/MenuBarPanelTests.swift \
  -o "$SCRATCH/menubar-panel-tests"
"$SCRATCH/menubar-panel-tests"

xcrun swiftc \
  Sources/ServicesHub/ControlProtocol.swift \
  Sources/ServicesHub/ControlMainActorBridge.swift \
  Tests/ControlMainActorTests.swift \
  -o "$SCRATCH/control-main-actor-tests"
"$SCRATCH/control-main-actor-tests"
