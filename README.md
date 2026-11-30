<div align="center">
  <img src="docs/images/services-hub-header.png" width="532" alt="services-hub" />
  <p><strong>See and manage your local servers, bots and background processes from one Mac window.</strong></p>
  <a href="https://github.com/driptothebone/services-hub/releases/latest">Download for macOS</a> · <a href="docs/CLI.md">Command line</a> · <a href="LICENSE">License</a>
  <p><sub>Part of the <strong>tic-tools</strong> suite: visualizer · voice-hub · snippet-bar · services-hub</sub></p>
</div>

services-hub is a macOS app for observing and managing your servers, bots, and
daemons. Its primary surface is a management window, with an optional menu-bar
popover for quick controls and a WidgetKit extension for desktop status.

It ships with **zero built-in managed services**. Each service is a user-defined JSON
manifest. **All items are observe-only by default.** Trust its exact contents, then
explicitly opt that item into control before services-hub can start or stop it.

There is no Linux desktop app yet. See [Linux](#linux) for what runs there.

## Two looks

**Retro CRT is the default.** Prefer native macOS controls? Choose **Standard** in **Settings › Appearance › Theme**.

| Retro CRT — default | Standard — opt-in |
|---|---|
| <img src="docs/images/services-hub-retro-dashboard.png" width="420" alt="services-hub dashboard in the Retro CRT theme" /> | <img src="docs/images/services-hub-standard-dashboard.png" width="420" alt="services-hub dashboard in the Standard theme" /> |
| <img src="docs/images/services-hub-retro-popover.png" width="260" alt="services-hub Retro CRT popover with rectangular Settings gear and grey Dashboard and Quit footer" /> | <img src="docs/images/services-hub-standard-popover.png" width="260" alt="services-hub Standard popover with rectangular Settings gear and grey Dashboard and Quit footer" /> |

Screenshots use sample services, not a real machine.

## Install

1. Download **`Services-Hub-1.3.19.dmg`** from [GitHub Releases](https://github.com/driptothebone/services-hub/releases/latest).
2. Open the disk image, drag **Services Hub.app** to **Applications**, then eject the image.
3. Open **Services Hub.app** from Applications. The release is Developer ID signed and notarized by Apple. If macOS shows its usual first-open confirmation, click **Open**. If it blocks the app instead, see [First-open troubleshooting](#first-open-troubleshooting).
4. The Dashboard shows local discoveries without controlling them. If the window is closed, click the menu-bar icon and choose **Dashboard**. To keep watching a particular service, choose **Scan for Services → Scan → Add**.

The GitHub download runs on macOS 14 or later on Apple Silicon and Intel.

### First-open troubleshooting

If macOS blocks the GitHub release, run `shasum -a 256 Services-Hub-1.3.19.dmg` in the download folder and compare the result with the SHA-256 checksum published with the release. If the checksum is missing or does not match, stop. Only if it matches and macOS says it cannot verify the developer or check for malware, use **System Settings → Privacy & Security → Open Anyway** for this copy. Do not override a warning that the app is damaged or harmful, disable Gatekeeper or remove quarantine.

## How to use it

### Make a service managed by services-hub

1. Open the menu-bar icon, then **Dashboard**. Choose **Scan for Services → Scan →
   Add** to watch an existing service, **Add Service** to fill in a service form,
   or **Add from file…** for an existing manifest. Everything starts observe-only;
   imported manifests are untrusted. Scan results without a launchd job can only
   be watched, not controlled.
2. Review the exact command and ownership mode, then choose **Trust** or
   **Save & Trust**. **Trust still leaves the service observe-only.**
3. In **Edit**, enable **Allow Services Hub to turn this on and off**. The row
   now gets an **on/off switch**; permission alone does not start anything.
   Launchd jobs are controlled through launchd. Editing a manifest resets this
   permission, so review and opt in again.

For an agent, copy the block in **Settings › Agents**. Agents can add and observe
services; control needs your review and Trust (in the app, or `trust <id> --yes`
after you said yes), plus your explicit OK before the agent enables it. See [Safety and ownership](#safety-and-ownership)
and [the CLI workflow](docs/CLI.md).

### Everyday controls

Use each row's **⋯** menu to edit, duplicate, reveal its manifest, view its log,
rename, hide, or delete it. **Open in Browser** appears for a TCP port or web
address in both the dashboard and menu-bar popover. It opens the health URL’s
origin or `http://127.0.0.1:<port>/`; **Edit → Address to open** sets an optional
HTTP(S) override (manifest field `open_url`). **Remove Only** leaves its process
running; **Stop & Remove** first requests a stop only for trusted opted-in entries.
Disabling permission does not stop anything.

The menu-bar popover has a **wide rectangular Settings gear** that opens the
dashboard on Settings, plus small grey **Dashboard** (bottom-left) and **Quit**
footer links. Settings also opens from the dashboard gear or **Settings…** (⌘,).
The dashboard gear lights yellow in Settings; click it again to return.

Settings pages are **Appearance, Discovery, Machines, General, Agents, About**, in that
order. **Settings › Appearance** contains **Theme**, **Accent colour**, **CRT
refresh sweep**, **Colour menu-bar icon**, **Show in Dock** (off by default), and
**Show in menu bar** (on by default), in that order. Dock and menu-bar visibility
are independent and both may be off. Open from Finder/Spotlight or run
`services-hub open` to bring the dashboard back without changing either preference.
Only one copy runs at a time; opening another brings up the running copy.

**Quit** stops observation/respawn and the private
control socket, not the user's services. Reopening resumes supervision from the
new opted-in wanted flags only. Legacy flags are ignored. Permission grants do not
start anything; explicitly start to establish fresh intent. Editing a manifest resets
control permission and never stops/restarts its predecessor.

Runtime logs and state are private files under `~/.config/services-hub/runtime/`.
Captured service output is not redacted. Supervised output rotates at 10 MiB with one retained archive; cooperative output does not have that cap. Do not print secrets. The widget is a last-known snapshot, not proof that the app is still running.

### Languages

The app and desktop widget follow the macOS preferred language: **French** when
selected, with **English** as the development/fallback language. There is no
in-app language switch; relaunch after changing the system or per-app language.
Settings › Agents’ copyable instruction and all CLI output stay English for
agents. Service names, manifest fields, commands and paths are not translated.

## Safety and ownership

- Commands are explicit executable paths plus argument arrays, never shell strings.
- Existing manifests upgrade to observe-only, even with old `wanted=true` flags.
  No launchd control is sent; KeepAlive jobs keep running under their own owner.
- Only trusted, explicitly opted-in rows show an on/off toggle. **Edit → Allow
  Services Hub to turn this on and off** grants permission per manifest generation.
- Opted-in **supervised** services persist wanted state and use exponential respawn
  backoff with a five-retry ceiling. **Cooperative** controls are one-shot requests.
- Stop signals only a services-hub launch with a persisted PID and matching kernel
  start identity. It never adopts a port, pgrep match or external PID file to kill.
- Health is not ownership: an unrelated TCP/HTTP listener appears as **port in use
  by another process / unknown**. A live owned child is never spawned twice merely
  because a health check fails. Every queued action rechecks trust and generation.
- `launchd` jobs are controlled through launchd. Shared `switch` manifests write a
  desired-state file; they never start or signal the owning app.
- Secrets can be stored in the macOS login Keychain instead of plaintext manifests.

See [the manifest reference](docs/EXTENSIBILITY.md). **Scan for Services** opens a
read-only scan of what is listening on this Mac — ports with their bind address,
process, app and launchd job, grouped into web dashboards & servers, bots &
gateways and other — plus your launchd jobs. Apple/system entries stay hidden unless
you turn on **Show system**. Only clicking **Scan** collects results. **Add** watches
an entry read-only; turning it on and off is a separate explicit opt-in (launchd jobs
only, after review). Rename or hide anything; names and hiding are display-only. The
bundled dashboard helper uses the same scanner; see
[the discovery protocol](docs/DASHBOARD-INTEGRATION.md).

## Configure services

The app reads `~/.config/services-hub/services-enabled/`. The form writes a reusable
source to `services-available/` and an enabled symlink. The watcher reloads changes
without relaunching; removing an enabled manifest does not stop its running process.

```json
{
  "schema_version": 1,
  "id": "org.example.local-web-server",
  "name": "Local Web Server",
  "category": "Servers",
  "mode": "supervised",
  "cwd": "~/Projects/example",
  "command": "/usr/bin/python3",
  "args": ["-m", "http.server", "8000", "--bind", "127.0.0.1"],
  "healthcheck": { "type": "tcp", "host": "127.0.0.1", "port": 8000 }
}
```

Before using this example, set `cwd` to a directory you intend to serve and check that the Python path exists. The `--bind` argument limits access to this Mac. See [sample manifests](examples/README.md).

An agent can propose manifests after finding the exact executable, arguments and
working directory. Ask it to show that list before enabling anything, never use shell
command strings, and leave external manifests untrusted until you review them.

## Privacy

services-hub has no account system, advertising, analytics, telemetry or automatic crash reporting. It does not send service manifests, process scans, logs, preferences or Keychain values to the developer. See [PRIVACY.md](PRIVACY.md) for what it reads, stores and shares.

## Use it from the command line or with an agent

The bundled **`services-hub` CLI** can do everything a person can do in the app
(the [parity list](docs/CLI.md#parity-with-the-app) says how): status, list,
show, doctor and `scan`, plus `add`/`import`/`edit`, `add --scan <key>` (watch a
scan result read-only), `hide`/`unhide`, `rename`, `favorite`, monitoring-only
`remove`, `trust <id> --yes` / `untrust <id> --yes`, `secret <id> set|remove <NAME> --yes`
(the editor's Keychain secrets; the value comes from stdin, never an argument), `control <id> on --yes` /
`off` (managed opt-in), `start` / `stop`, every setting, `open` and `quit`.
**The CLI is on by default:** at first launch the app links it as
`~/.local/bin/services-hub` (only where that path is free or already a services-hub
link, never over someone else's file). Settings › Agents shows the link and whether
your terminal's `PATH` has `~/.local/bin`, with Remove (remembered) and Reinstall;
`services-hub cli status|install|remove` does the same from a terminal.
`trust` and `untrust` grant or withdraw control, so they refuse without `--yes`
(exit 4: "this lets the tool start and stop this service: check with the user first");
`control <id> on` grants control and refuses the same way ("this grants control: check
with the user first"); `secret` refuses the same way, before it reads anything from stdin.
Settings › Agents has one block to paste to your agent: the CLI path, what is read-only, and the exact control steps (`trust <id> --yes`, then `control <id> on --yes`, each only with your OK). Imports remain untrusted until trusted. Control requires
trust plus explicit opt-in. Same-UID private socket rules are unchanged; mutations
return JSON and never launch the app. See [CLI reference](docs/CLI.md) for the current agent workflow.

## Linux

There is no Linux desktop app yet. On Linux, the `services-hub` command, built from source, scans local services and systemd user units. It can share read-only results with a paired Mac and never starts or stops anything. Setup is in [services-hub on Linux](docs/LINUX.md).

## Build from source

Xcode is needed only to build from source. The Xcode project builds the app, widget and both command-line helpers without external Swift package dependencies.

With Xcode selected, run this from the repository root to build an ad-hoc-signed copy without a private signing certificate:

```sh
xcodebuild -project "Services Hub.xcodeproj" -scheme "Services Hub" \
  -configuration Release -derivedDataPath .xcbuild-verification \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build
codesign --verify --deep --strict .xcbuild-verification/Build/Products/Release/ServicesHub.app
```

This build is not notarized. Do not replace a signed installation with it. The [bounded build](docs/BUILD-STORAGE.md) and raw `build.sh` instead use the project's configured local signing identity. Release verification and packaging are separate steps with an external privacy policy; they are not needed for a source build.

Contributor checks:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s scripts/tests -v
bash scripts/test-cooperative.sh
```

### Developer ID distribution

The local build keeps its existing manual signer and designated requirement.
`notarize.sh` is a **separate, explicit staging route**: it requires an input app,
a new output directory, a certificate fingerprint and team. It never submits by
default or modifies the input/installed app. See [DISTRIBUTION.md](docs/DISTRIBUTION.md)
for signing-only preparation and the separately authorized notarization/DMG route.
This workflow is for release maintainers, not for installing the published download.

### Public source export

```sh
python3 scripts/export_public_snapshot.py /path/to/new-public-source
bash scripts/verify_fresh_snapshot.sh
```

Only exact committed files in `scripts/release-allowlist.txt` are exported, from the
same commit as the allowlist. Private notes remain versioned here, not exported.
The strict privacy gate requires an external reviewed denylist; see
[PUBLIC-EXPORT.md](docs/PUBLIC-EXPORT.md). Never publish this repository's history.

## License

MIT © 2026 driptothebone. See [LICENSE](LICENSE) and
[THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES).
