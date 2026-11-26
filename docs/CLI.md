# Command-line reference — read-only default, opt-in control

The app bundles `Contents/Helpers/services-hub` and links it as
`~/.local/bin/services-hub` by itself on first launch (and again at a later
launch when the link is missing), so a terminal can run plain `services-hub`
once `~/.local/bin` is on `PATH`. See [The ~/.local/bin link](#the-localbin-link).

```sh
"/Applications/Services Hub.app/Contents/Helpers/services-hub" --help
services-hub cli status
services-hub open
services-hub status --json
services-hub list
services-hub scan --json
services-hub refresh
services-hub favorite port-8080-127-0-0-1-node
services-hub settings auto-refresh 15m
services-hub mode manual
services-hub folder create Development
services-hub pick port-8080-127-0-0-1-node
services-hub move port-8080-127-0-0-1-node Development
services-hub show org.example.worker --json
services-hub doctor
services-hub version
services-hub commands --json
```

Everything a person can do in the app can be done here, except what macOS
reserves for a person; [Parity with the app](#parity-with-the-app) lists every
button, menu item and setting with its command. `open` shows the window, launching the
CLI’s containing app bundle if needed; `quit` quits the app (services keep running). Most read-only commands expose existing observations; `scan` takes fresh ones. Mutations below are
explicit requests through the same same-UID socket; new items remain untrusted and
observe-only. **Commands that grant or withdraw control, or store or remove a secret,
need `--yes`** (`trust`, `untrust`, `secret`, `control <id> on`): without it they refuse
with exit 4 and `confirmation_required` (for `trust`: "this lets the tool start and stop
this service: check with the user first"; for `control <id> on`: "this grants control:
check with the user first"); an agent asks the user before adding it.
The click-triggered discovery bridge remains a separate read-only
protocol. Settings › Agents in the app shows the `~/.local/bin` link and has one copyable
block for an agent: the CLI's path, what is read-only, and the control steps
(`trust <id> --yes`, then `control <id> on --yes`, each only with the user's OK).

## Commands

| Command | Result | Needs the running app |
|---|---|---|
| `open` | Bring the dashboard window forward, even with both Dock/menu-bar icons off. Does not change preferences or control services. A bundled CLI launches its own app if stopped; a standalone CLI can only reach a running app. | No (bundled CLI) |
| `status` | App availability and counts of enabled, observed-running, unobserved and faulted rows; UTC snapshot time. | Yes |
| `list` | The app's currently enabled rows, including untrusted rows, each with its `section` and `favorite` flag, plus `sections` (the automatic view, see below), `lastScanAt` and `myList` (manual mode, see below). Not an available-manifest disk scan. | Yes |
| `show <id>` | One enabled row matching an exact public identifier. | Yes |
| `doctor` | Snapshot checks: trust (rows with a control channel), faults, stale/unobserved rows, withheld IDs and verified control channel. No repair or new probes. | Yes |
| `scan [--system] [--hidden] [--all]` | Read-only scan of listening TCP/UDP ports and launchd jobs, run by the app: key, name, group, `section`, `pageURL` (dashboards), `favorite`, ports with bind address, pid, process, app, launchd label, `picked` (in my list). Default view = the app's sheet: no Apple/system, hidden or already-added entries; `--system`/`--hidden` add those, `--all` shows everything. | Yes |
| `refresh` | Scan now (as `scan`) and ask the app to re-check every enabled item. Returns `scanned`, `results`, `scannedAt`, `statusCheck: "requested"`; the new observations show in later `list`/`show`. | Yes |
| `favorite <id\|key>`, `unfavorite <id\|key>` | Star or unstar a list item or a scan result: it shows in Favorites on top of the app's view and of `list`'s `sections`. Display only. | Yes |
| `settings` | Every app setting, as the commands below spell it: `autoRefresh`, `theme`, `accent`, `crtSweep`, `menuBarIconColour`, `showInDock`, `showInMenuBar`, `showSystem`, `launchAtLogin`. | Yes |
| `settings auto-refresh off\|5m\|15m\|1h\|6h` | "Refresh automatically": `off` (default) scans only when the popover or window opens, on Refresh and on `scan`/`refresh`; an interval also scans that often while the app is closed. | Yes |
| `settings theme retro\|standard`, `settings accent app\|system`, `settings crt-sweep on\|off` | Settings › Appearance (Retro is the default; the accent acts in Standard, the sweep in Retro, as in the app). | Yes |
| `settings menu-bar-icon-colour\|show-in-dock\|show-in-menu-bar on\|off` | Settings › Appearance: coloured menu-bar icon, Show in Dock, Show in menu bar (both may be off; `open` brings the window back). | Yes |
| `settings show-system on\|off` | Settings › Discovery › Scan › "Show system processes" (the app's scan sheet; `scan --system` always lists them). | Yes |
| `settings launch-at-login on\|off` | Settings › General › "Launch Services Hub at login". Reports the login item's real state; when macOS wants approval, `humanStep` says so (approving is the person's step). | Yes |
| `trust <id> --yes` | The app's **Trust** button: approves this exact manifest (stores its SHA-256 under `service.trust.<id>`); same rules (a current item with a control channel; observe-only items have nothing to trust). Control stays a separate opt-in. **This lets the tool start and stop this service: check with the user first.** Without `--yes`: exit 4, nothing sent. | Yes |
| `untrust <id> --yes` | Withdraw the approval: clears the trust hash and, like `control <id> off`, control permission and on intent, so a later trust never revives an old opt-in. Never stops anything. Without `--yes`: exit 4. | Yes |
| `secret <id> set <NAME> --yes`, `secret <id> remove <NAME> --yes` | The editor's "Secrets — NAME=value" field, one name at a time. `set` reads the value **from stdin only** (one line, not empty, at most 2048 bytes, one trailing newline dropped; never an argument, never printed, logged or in any reply), stores or replaces it in the login Keychain (`com.local.servicesapp.secrets`, account `<id>::<NAME>`, exactly where the editor puts it) and lists `NAME` in the manifest's `secret_env`; `remove` deletes the Keychain item and drops `NAME` from `secret_env`. `NAME` is an environment-variable name (`[A-Za-z_][A-Za-z0-9_]*`, at most 64). **A secret reaches a process this service runs: check with the user first.** Without `--yes`: exit 4, stdin not read, nothing sent or changed. Replacing a name the manifest already lists changes only the Keychain; listing or dropping a name changes the manifest, so, like `edit`, the new generation is untrusted and not opted in (`humanStep` says so). A refused Keychain write keeps the previous value (`secret_refused`, exit 5); a changed item is `stale_generation`. | Yes |
| `edit <id> <file>` | The editor's Save for an agent: replace this item's manifest with the file's (same id; a new id is `add`). The new generation is untrusted and not opted in; the running predecessor is not restarted or stopped. | Yes |
| `quit` | Quit Services Hub, like its Quit menu item; services keep running. | Yes |
| `cli`, `cli status\|install\|remove` | The `~/.local/bin/services-hub` link: show it (state, target, `onPath` for this shell's `PATH`, `removedByUser`), link this copy, or remove it (remembered). Only the helper inside Services Hub.app links itself. | No |
| `mode`, `mode automatic\|manual` | Show or set the view. `automatic` (default): everything the scan finds, in sections. `manual`: only what you picked, in your folders. Switching keeps both: picks and folders are never dropped. | Yes |
| `pick <id\|key>`, `unpick <id\|key>` | Add a list item or a scan result to my list, or take it out (no folder: it sits in its automatic section). Display only: nothing is watched, added, started or stopped. | Yes |
| `folder create\|delete\|up\|down <name>`, `folder rename <name> <new-name>` | Your own folders for manual mode, in your order. Names: one line, ≤ 64 characters, unique without regard to case, not `auto`, not starting with `-` (the app and the CLI take the same names). Only an empty folder can be deleted. | Yes |
| `move <id\|key> <folder\|auto>` | Move a picked row into a folder, or back to its automatic section with `auto`. | Yes |
| `add --scan <key>` | Watch a scan result read-only: a launchd job keeps its label (control possible later after review + opt-in); anything else becomes an observe-only item with no control channel. Untrusted from the CLI. Needs a `scan` first. | Yes |
| `hide <id\|key>`, `unhide <id\|key>` | Hide or show a list item (still monitored) or a scan result. Display only. | Yes |
| `rename <id\|key> <name>`, `rename <id\|key> --clear` | Set or clear the display name (≤ 64 characters, one line, nothing credential-shaped). Never rewrites the manifest, so trust and control permission are kept. | Yes |
| `add <file>`, `import <file>` | Copy exact manifest bytes into monitoring; reject duplicate IDs/files, never overwrite. Untrusted, control off, even on reimport. | Yes |
| `remove <id>` | Remove monitoring only; never stop or kill. | Yes |
| `control <id> on --yes` | Opt the trusted current generation into control ("managed"). No start/stop sent. Refused for observe-only items, which have no control channel. **This grants control: check with the user first.** Without `--yes`: exit 4, `confirmation_required`, nothing sent. | Yes |
| `control <id> off` | Revoke control and wanted intent; leave any process running. | Yes |
| `start <id>`, `stop <id>` | Queue a lifecycle request only for a trusted opted-in current generation. | Yes |
| `version`, `--version` | CLI version, control protocol version, `app: null` with reason `offline_command`. | No |
| `commands` | Catalogue of arguments, options, offline/mutation/confirmation/secret flags. | No |
| `help`, `--help`, `-h` | Usage. `<command> --help` also works offline. | No |

`--json` works before or after the command. Unknown options, extra arguments and
repeated `--json` are usage errors. Mutations always emit JSON, even without `--json`.
`trust`, `untrust`, `secret` and `control <id> on` exist only with `--yes` (exit 4 without it;
there is no `--confirm`); there is no `--launch`
and the control socket has no network transport (paired machines are asked by the app, below). `--system`, `--hidden` and `--all` are scan options. Import and edit accept a local
manifest file (at most 1 MiB, regular target; symlinks allowed), not arbitrary code
or an arbitrary-path output reader. Relative file paths resolve in the CLI's cwd.

### Agent workflow and lifecycle semantics

```sh
services-hub scan --json                        # what is listening; read-only
# Substitute a key from your scan in these examples:
services-hub add --scan port-8080-127-0-0-1-node # watch it read-only
services-hub rename scan.port-8080-127-0-0-1-node "Example web server"
services-hub hide scan.port-8080-127-0-0-1-node
# Or bring your own manifest:
services-hub add /absolute/path/to/gateway.json
# Show the user the item and its command; only with their OK:
services-hub trust org.example.gateway --yes   # or they click Trust in the app
services-hub control org.example.gateway on --yes
services-hub start org.example.gateway
services-hub show org.example.gateway --json
services-hub stop org.example.gateway
services-hub control org.example.gateway off
services-hub remove org.example.gateway
```

There is no automatic trust workaround: `trust` needs `--yes`, which an agent adds only
after the user said so, and it approves the exact bytes on disk, as the button does.
`control <id> on` needs `--yes` (it grants control: without it, exit 4 and nothing
changes), and `--yes` cannot bypass trust. Permission is stored per ID + exact file generation
(content hash, path and filesystem identity), not in the manifest. Editing or
replacing the manifest requires fresh opt-in; edits never restart the predecessor.
Trust alone, opt-in alone, import and removal never start/stop a service. Old wanted
flags are ignored on upgrade and cleared on opt-in. Launchd KeepAlive jobs remain
untouched until an explicit authorized request.

Start/stop returns `accepted:true, completed:false`, **not completion or ownership**.
The serial queue revalidates trust, opt-in and exact disk generation immediately
before execution. For supervised starts it also checks current wanted intent;
stops cannot override newer on intent. `show` reports later observations or faults.
After a timeout, inspect state before retrying: a request may have been accepted.
Supervised start establishes persistent intent; cooperative actions are one-shot.
Respawn uses exponential backoff with five retries, then faults until a new off/on
request (or app session). A live owned child is never duplicated for a failed probe.

Process stop requires a persisted Services Hub launch identity (PID, executable,
kernel start time and definition fingerprint). Legacy numeric PID records, port
listeners, pgrep matches and external pidfiles grant no stop authority. Native
`launchd` and `switch` manifests instead ask their owner through the named channel.

A `hide`/`unhide`/`rename`/`favorite`/`unfavorite` target is an enabled manifest id when one matches
exactly, otherwise a key from the most recent scan (CLI or app). Scan keys are
stable across rescans (`job-<label>` for a launchd job, `port-<port>-<process>` or
`udp-<port>-<process>` for a listener; never a PID), so names and hiding survive.
A TCP listener bound to one address of this Mac has that address in its key
(`port-8080-127-0-0-2-python3`, `:` spelt `x` for IPv6), so two programs on the
same port but different addresses are two results; a wildcard bind (`*`,
`0.0.0.0`, `::`, all addresses) keeps `port-<port>-<process>`. Names, hides and
stars saved under an older port-only key move to the new key the next time a scan
shows that listener. An item added from a scan has the id `scan.<key>`.

### Automatic sections, favorites and refresh

The app's popover and window sort what the last scan found, plus your list
items, into sections. `scan` reports each result's `section`; `list` reports each
item's `section` and the whole view as `sections`: an ordered array of
`{section, count, rows}` with `favorites` first, then `dashboards`, `gateways`,
`servers`, `jobs` and `system`. Empty sections are left out, hidden rows too.
`system` (Apple/system entries, collapsed in the app) has its `count` only and
`rows: []`; `scan --system` lists them. A row is `{kind: "item", id, name,
section, pageURL}` or `{kind: "scan", key, name, section, pageURL}`. A scan result
already watched by a list item appears once, as the item.

Section rules, in order (deterministic, no other heuristics):

1. `system`: Apple/system processes and jobs (the scanner's existing system flag).
2. `dashboards`: a listening TCP port answered `GET /` with a web page: a 2xx
   reply typed `text/html` or `application/xhtml+xml` (an untyped reply whose
   body starts with `<!doctype html` or `<html`), or a 301/302/303/307/308
   redirect to a relative path, the loopback or the same address (a web UI
   sending you to its login page; never followed). `pageURL` is the address the
   Open link uses, `http://127.0.0.1:<port>/` for loopback and wildcard binds,
   `http://[::1]:<port>/` for IPv6 ones, else the bound address.
3. `gateways` ("Gateways & bots"): the name, process, app or launchd label
   contains `gateway`, `bot`, `telegram` or `relay` (case-insensitive). For a
   list item: its display name, manifest name, id, category, launchd label or
   observed process.
4. `servers` ("Servers & APIs"): any other listening port (TCP or UDP), or a list
   item whose health check uses a port.
5. `jobs` ("Background jobs"): everything else, such as launchd jobs without a port.

A list item that watches a scan result (same launchd job, scan key or health
endpoint) takes that result's section and Open link. A health endpoint is an
address and a port: it is the listener bound to exactly that address, else a
wildcard listener on the port; a program on another address of the same port is
never matched, never hidden by the item and never lends it its section or link.
The dashboard check sends one plain HTTP/1.0 `GET /` per user TCP port per scan
(at most 64 ports, in parallel; 0.5 s per port in the app, 0.35 s from the CLI),
only to the loopback or the port's own bound address, with no cookies or
credentials, reads at most 4 KiB, keeps nothing and follows no redirect.
Apple/system ports, host names and scoped (link-local) addresses are never asked.
The answer belongs to the address that was asked: a listener on the same port
but another bind address is not asked, so it is not called a dashboard and its
Open link never points at the other one.

Refresh on open, idle otherwise: while the popover and window are closed and
`autoRefresh` is `off`, the app runs no timer, no scan, no status probe and no
helper process. Opening the popover or window shows the last results at once,
then scans in the background (a small indicator shows it; an open within ten
seconds of the last scan reuses it) and re-checks every item; while one of them
is open, items keep the usual status check. There is no exception: a supervised
item you switched on keeps its saved on/off intent, but while the app is closed
it is not checked or respawned in the background (start and stop stay explicit,
and the intent is applied again at launch). `list` and `show` while the app is
idle report the last observations (`stale` or `not_yet_observed`); run `refresh`
for fresh ones. Manifest removal updates the configured inventory and widget
snapshot without waiting for a new scan or probe. Automatic still shows
read-only scan results: Remove Only and `remove` do not stop or hide the
underlying job. Automatic omits Delete for services currently represented by
a scan result. Delete remains available in Manual for configured items.

Favorites, names and hidden flags are display choices stored in the app's
defaults (`curation.favorites`, `curation.names`, `curation.hidden`), keyed by
manifest id (`item:<id>`) or scan key (`scan:<key>`); they survive relaunches and
updates and never rewrite a manifest. `autoRefresh` is stored as
`discovery.autoRefresh`. A managed item's on/off state is kept as before: control
permission per exact manifest generation, and a supervised item's on/off intent,
both in defaults, so neither is lost on relaunch or update.

### Manual mode and your folders

`mode manual` shows only what you picked, in your own folders, in the popover,
the window and `list`'s `myList`; `mode automatic` (the default) shows
everything, as above. In Manual, open Add to my list… to pick a configured
service or a scan result. The sheet lists configured services even before a
scan. The CLI equivalents are `pick <id>` and `pick <key>`, respectively.
Remove from my list is available in Manual only and does not delete the item
or change Automatic. A picked row without a folder sits in its automatic section;
Favorites stay on top in both modes. The first time the list is written, every
existing item (today's manifests) is picked, without a folder, so switching to
Manual keeps your setup; a service you add while Manual is on joins the list.
A picked scan result that is added as an item stays picked, in its folder, as
that item; its old scan key keeps working for `move`/`unpick`, also while that
service is switched off and its program still shows in the scan (unless you
picked that scan row again: then the key names the row, and the kept item
stays reachable by its own id, `scan.<key>`). A pick that is
no longer an item and not in the last scan stays visible (`missing: true`)
until you unpick it.

`list` reports `myList`: `{mode, listFile, folders, picks, sections}`.
`listFile` is `absent` (nothing written yet), `ok` or `refused`. `sections` is
the manual view: `favorites` first, then each folder in order as
`{section: "folder", folder, count, rows}` (empty folders too), then the
automatic sections of unfiled picks; hidden rows are left out. A row is the
automatic view's row plus `missing`. `mode`, `pick`, `unpick`, `folder` and
`move` reply with `mode`, `folders` and `processAction: "none"`.

Storage: `~/.config/services-hub/my-list.json` (0600), versioned
(`"schema": "services-hub-my-list/1"`) and written atomically (a private
temporary file, flushed, then renamed over). Manifests are never touched. A file
that is not one this version wrote (another schema or version, invalid content,
a symlink, a folder, another owner, over 1 MiB) is refused and **never
overwritten**: the app then shows the automatic view, and every list change
fails with `my_list_refused` (exit 5) until you move that file away.

### Paired machines

Another computer running `services-hub serve` (Linux, see [LINUX.md](LINUX.md))
can be shown by this Mac as its own group, with the same sections, read-only.
The app asks each paired machine for a scan whenever it scans itself (popover or
window opens, Refresh, `refresh`, Refresh automatically); nothing is asked while
it is idle.

| Command | Result | Needs the running app |
|---|---|---|
| `machine add <name> <address> [--port N] --yes --token-stdin\|--token-file <path>` | Pair a machine: its IP address on the loopback, local network or Tailscale (no host names, no public addresses), port (default 7788) and the token generated by `services-hub pair` on that machine. Without `--yes`: exit 4, `confirmation_required` ("This shares a secret: check with the user first."). The token is read from stdin or a regular file (at most 4 KiB), never from argv, goes to the app over the private socket only, and is stored in `~/.config/services-hub/machines.json` (0600). | Yes |
| `machine list` | Each paired machine: `id`, `name`, `address`, `port`, `status` (`not_yet_reached`, `reachable`, `unreachable`, `unauthorized`, `invalid_reply`), `lastSeen`, `platform`, and `sections` (the `list` shape, `kind: "scan"` rows) when reachable. Never a token. | Yes |
| `machine remove <id>` | Forget the machine and its token. Revoke it on the other machine with `services-hub pair revoke <id>`. | Yes |

An unreachable machine is reported as such with its last-seen time; its old rows
are not shown as current. A dashboard on a paired machine has an Open address
only when it listens on all addresses or on the address you paired with.

### Service fields and privacy

Each row contains `id`, `name`, `hidden`, `favorite`, `section`, `controlChannel` (`none` for observe-only,
`exec`, `launchd`, `switch`), `mode`, `kind` (server/daemon), `enabled`, `trusted`,
`wanted`, `running`, `fault`, `pendingAction`, `observedAt`, `observation`,
`controlAllowed` and `status`. Status is `unknown` before observation, otherwise
`running`, `stopped` or `port_in_use_by_other`. An unrelated TCP/HTTP response never
counts as running/owned; it is unknown port occupancy. `running` for non-network
health is liveness only, never signal authority.
Cooperative `wanted` is null with an explicit reason: it has no persistent intent.
Before the exact manifest generation's first poll, `running` and `observedAt` are
null and `observation` is `not_yet_observed`. Observations over ten seconds old are
`stale`; otherwise they are `recent`. Snapshot time is not a fresh health probe.

Since 1.3 the display name (`name`, the owner's rename or the manifest name) is
exported so a CLI user can see what they act on; a credential-shaped name is
withheld as null with `nameReason`. Scan results export the process-derived names
the scanner already reduced (executable basename, `.app` name, launchd label — each
dropped when credential-shaped), bind addresses, ports and PIDs. Fault details,
notices, argv, env, secret values, healthcheck URLs, a manifest's launchd label and
raw filesystem paths are **not exported**. Fault presence is
summarized as `reported_by_app_details_withheld`. IDs are restricted to conservative
ASCII public tokens with optional dotted segments (at most 128 bytes; each segment
starts with a letter, then letters/digits/underscore/hyphen, at most 32 characters),
and credential-shaped
or secret-labelled IDs are withheld as null with `idReason`. `show` rejects unsafe
IDs without echoing input. Identifiers are public metadata, not a place for secrets;
no heuristic can recognize every possible secret embedded in an otherwise normal ID.
Review withheld rows and fault details in the app.

`doctor` exits 0 when its checks complete, even if `healthy` is false; read the
counts and `humanStep`. Manifest validity/permissions on disk, executable presence
and login-item approval are not checked by snapshot commands. The output marks
those unavailable checks explicitly rather than claiming a clean bill of health.

## The ~/.local/bin link

If needed, add the following line to your shell’s startup file (`~/.zprofile` for macOS’s default login shell), then open a new terminal:

```sh
export PATH="$HOME/.local/bin:$PATH"
```

On first launch, and at a later launch when it is missing, the app links its bundled
helper as `~/.local/bin/services-hub` (creating `~/.local/bin` if needed). It links
**only** where nothing exists yet, or replaces a link that is broken and points into a
Services Hub app (the app was moved). A file, a folder, or a link to anything else,
including a working link to another copy or another app's helper, is left alone: never
overwritten, followed or removed. A Services Hub app is one whose `Info.plist` says
`com.local.servicesapp`; when the bundle is gone, only the name counts (`Services
Hub.app`, `ServicesHub.app` or a Finder copy of them). Linking never stops the launch;
a failure is one line in the services log.

Settings › Agents › Command-line tool shows the path, its state and whether your
terminal's `PATH` (asked from your login shell) has `~/.local/bin`, with **Remove**
(and **Reinstall** once removed, or when it points at another copy). A removal is
remembered in `~/.config/services-hub/cli-link-removed` (0600), so later launches leave
it removed until Reinstall or `services-hub cli install`. A scratch app started with
`SERVICES_HUB_HOME_DIRECTORY` links and remembers under that folder only.

```sh
services-hub cli              # = cli status: link, state, target, onPath, removedByUser
services-hub cli remove       # remove our link, remember that
services-hub cli install      # link this copy again (also replaces a link to another copy)
```

`state` is `installed` (this copy), `missing`, `other_copy` (another Services Hub),
`foreign_link` or `foreign_file`. `install` refuses someone else's file or link
(`link_refused`), and a standalone build outside Services Hub.app has nothing to link
(`no_bundled_helper`). `cli` never needs the app.

## Parity with the app

Everything a person can do in the app is a command; the exceptions are a closed list:
`person:` what macOS reserves for a person, and `ui:` moving around the app's own windows,
menus, text fields or Finder (no state of its own). There are no open items.
`scripts/tests/test_cli_parity.py` checks this table against every button, menu item,
switch and picker label in the app's sources.

| In the app | Command |
|---|---|
| Trust | `trust <id> --yes` (needs the user's OK; exit 4 without `--yes`) |
| Toggle (row switch) / Request Start / Request Stop | `start <id>`, `stop <id>` |
| Allow Services Hub to turn this on and off | `control <id> on --yes` (needs the user's OK; exit 4 without `--yes`), `control <id> off` |
| Edit… / Save / Editor fields / Check / All patterns must match / Owner / If it stops / Start automatically when Services Hub launches | `edit <id> <file>` with the changed manifest, then `trust <id> --yes` (the editor's Save trusts what you reviewed) |
| Add Service / Save & Trust / Duplicate / Add from file… | `add <file>` (a duplicate is a file with a new id), then `trust <id> --yes` |
| Delete… / Remove Only | `remove <id>` (monitoring only) |
| Stop & Remove | `stop <id>`, then `remove <id>` once `show` reports it stopped |
| Rename… / Restore Original Name | `rename <id\|key> <name>`, `rename <id\|key> --clear` |
| Hide / Show | `hide <id\|key>`, `unhide <id\|key>` |
| Star / Add to Favorites / Remove from Favorites | `favorite <id\|key>`, `unfavorite <id\|key>` |
| Automatic / Manual | `mode automatic\|manual` |
| Add to my list… / Pick / Remove from my list | `pick <id\|key>`, `unpick <id\|key>`; `scan` to find discovery keys |
| New Folder / Rename Folder… / Move Up / Move Down / Delete Folder | `folder create <name>`, `folder rename <name> <new-name>`, `folder up <name>`, `folder down <name>`, `folder delete <name>`; `move <id\|key> <folder\|auto>` files a pick |
| Add Machine | `machine add <name> <address> [--port N] --yes --token-stdin` (shares a secret: needs the user's OK; exit 4 without `--yes`), `machine list`, `machine remove <id>` |
| Open / Open in Browser | `list` or `scan` (`pageURL`; open it with your browser) |
| Scan for Services / Scan for Services… / Scan now / Scan | `scan` |
| Show system | `scan --system` |
| Show hidden / Show hidden items on the dashboard / Hide them / Hidden from the dashboard | `scan --hidden`, `list` (`hidden` on each row) |
| Add | `add --scan <key>`, then `trust <id> --yes` for a launchd item to match the sheet’s trust decision. Either way, control stays off. A port-only item stays read-only. |
| Refresh / Scanning… | `refresh` |
| Configured | `status` |
| Dashboard / Services Hub | `open` |
| About Services Hub | `version` |
| Quit / Quit Services Hub | `quit` |
| Theme | `settings theme retro\|standard` |
| Accent colour | `settings accent app\|system` |
| CRT refresh sweep | `settings crt-sweep on\|off` |
| Colour menu-bar icon | `settings menu-bar-icon-colour on\|off` |
| Show in Dock | `settings show-in-dock on\|off` |
| Show in menu bar | `settings show-in-menu-bar on\|off` |
| Show system processes | `settings show-system on\|off` |
| Refresh automatically | `settings auto-refresh off\|5m\|15m\|1h\|6h` |
| Launch Services Hub at login | `settings launch-at-login on\|off` |
| Remove / Reinstall | `cli remove`, `cli install` |
| Open Login Items… | person: approving a login item in System Settings is the person's step (`settings` reports it in `humanStep`) |
| Reveal Manifest / Open folder / Open Services Folder / Services folder | ui: shows Finder; the files are under `~/.config/services-hub/` (`services-available/`, see EXTENSIBILITY.md) |
| View Log | ui: opens the log in its default app; it is `~/.config/services-hub/runtime/serviceshub-<stem>.log` |
| Copy / Copied | ui: copies the agent instruction, shown in Settings › Agents |
| Settings… / Done / Cancel / Close / Minimize / Undo / Redo / Cut / Paste / Select All | ui: window, sheet and text-editing commands with no state of their own |
| Secrets (editor field) | `secret <id> set <NAME> --yes` (value on stdin), `secret <id> remove <NAME> --yes` (needs the user's OK; exit 4 without `--yes`) |

## JSON and exits

JSON mode writes exactly one object to stdout and nothing to stderr, without prompts:

```json
{"schema":"services-hub-cli/1","command":"status","ok":true,"result":{"appRunning":true,"enabled":0,"observedRunning":0,"unobserved":0,"faults":0,"snapshotAt":"2026-01-01T00:00:00Z"}}
```

```json
{"schema":"services-hub-cli/1","command":"status","ok":false,"error":{"code":"not_running","message":"Services Hub is not running. Open Services Hub, then retry.","exit":3}}
```

`command` is null for unrecognised/invalid input. Success has `result`; failure has
`error {code,message,exit}`, never both. Dates are ISO-8601 UTC. Human results are
plain text on stdout; human failures are one diagnostic on stderr.

| Exit | Meaning |
|---:|---|
| 0 | Read completed, monitoring/permission updated, or lifecycle request accepted (not necessarily completed). |
| 1 | Protocol/encoding failure or oversized message. |
| 2 | Usage error; nothing dispatched. |
| 3 | App unavailable/not running, or request/main-actor deadline elapsed. |
| 4 | Socket ownership, permissions, path or peer refused; or `trust`/`untrust`/`secret`/`control <id> on` without `--yes` (`confirmation_required`, nothing sent; for `secret` nothing read from stdin either); or `machine add` (a command that shares a secret) without `--yes`. |
| 5 | Mutation refused (untrusted, observe-only, busy, invalid/duplicate import, stale generation or a refused Keychain write; `folder_exists`, `folder_not_empty`, `my_list_refused`), or a `cli` link change refused (`link_refused`, `no_bundled_helper`, `link_failed`). |
| 6 | No enabled service matching the public ID (or, for `add --scan`/`hide`/`rename`/`favorite`/`pick`, no result with that key in the latest scan; for `unpick`/`move`, no such pick; no such folder). |

This versioned envelope and 0–6 exit table follow the suite's Visualizer convention,
not the older Voice Hub 0–9 table.

## Private local transport

Default: `~/.config/services-hub/control/control.sock`, resolved through `Paths` and
the existing `SERVICES_HUB_HOME_DIRECTORY` isolated-home override. Explicit
`SERVICES_HUB_CONTROL_SOCKET` overrides it in both app and client. Set the same
absolute path in both processes for an isolated test instance. Overrides are never
printed. Socket requests do not create the socket or launch the app. Only `open` explicitly launches it; `cli install` and `cli remove` manage the local link separately.

The app creates only the final control directory (0700), binds a Unix socket (0600),
and holds an owner-only regular `owner.lock` flock for its lifetime. A second instance
cannot steal a live socket. A stale socket is removed only while holding the lock,
after ownership/type/mode validation and an ECONNREFUSED probe. The lock file remains
on disk; it is not a stale-lock marker. On shutdown only the bound socket's matching
device/inode is removed. Existing foreign files, loose permissions and symlinks
(including parent components) fail closed, not auto-repaired. Use canonical paths,
not `/tmp` or `/var` symlink aliases, for overrides. Socket paths must fit macOS's
Unix socket path limit.

Both endpoints use `getpeereid` and require the same effective UID. This is a
same-user boundary, not isolation from malicious programs already running as you.
There is no TCP fallback. One newline-delimited JSON request (`services-hub-control/1`)
and reply per connection; HTTP/browser-shaped text is not a valid request. Limits:
8 KiB request, 1 MiB reply, three-second monotonic connection I/O deadline, four active
workers. Excess connections close without dispatch. Main-actor snapshot dispatch has
a one-second wait and at most four queued jobs, including expired jobs waiting for a
blocked actor to resume. Expired queued jobs never read app state. All service data
is copied from `ServicesAppState` on the main actor; workers do not call the process
runtime. `scan` is the one exception to "observations only": the worker runs the
same bounded read-only scanner as the app (fixed-argv `lsof` and `launchctl list`,
0.6 s per helper, plus the 0.35 s dashboard check) before the main-actor hop, so it fits the connection deadline (`refresh` also runs the scan); a
slow system can still return the documented timeout. Inventories over 2,000 rows fail with a size-limit error rather than silently
truncating. No command automatically retries.

## Verification

`bash scripts/test-cooperative.sh` includes protocol/envelope/exit tests, offline CLI
process tests, real Unix socket/CLI round trips with synthetic snapshots, permission
and symlink refusal, same-euid checks (mismatched expected UID without root), malformed
and oversized input, idle-client deadlines, duplicate-instance refusal and bounded
main-actor dispatch. These tests do not launch the installed app or touch live services.
`verify-release.sh` also requires the bundled CLI to be signed and universal.
