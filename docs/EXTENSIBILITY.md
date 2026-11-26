# Services Hub manifest reference

Each watched or controlled service is a JSON manifest you create in the app or add from a file. Services Hub does not ship with any enabled manifests.

## The model

A service is one self-describing JSON file. Services Hub watches a directory and
observes health. **Every item is read-only by default**, including old manifests
with wanted/autostart state. Launchd KeepAlive jobs remain running untouched.
Trust approves bytes; a separate **Edit → Allow Services Hub to turn this on and off**
permission enables control for this exact ID, content hash, path and filesystem
generation. Only trusted opted-in rows show a toggle. Removing monitoring or turning
permission off never stops a process. Edits reset permission and never restart the
predecessor. Agent imports remain untrusted until reviewed in the app.

Only after explicit opt-in does the manifest's **`mode`** select lifecycle behavior:

- **`supervised`** — Services Hub owns the lifecycle. The switch is persistent
  intent: the app resumes fresh opted-in wanted state at launch and respawns per
  `restart` with exponential backoff and a five-retry ceiling. A live owned child
  suppresses duplicate launch even if unhealthy. Permission alone never launches;
  opt-in clears legacy wanted flags, so explicitly start to establish new intent.
- **`cooperative`** — another owner (an agent such as Hermes, `launchd`, another
  app or supervisor) manages the process. Services Hub only observes and sends
  one-shot start/stop requests; it never persists desired state, never respawns,
  and reports honestly when the owner overrides a request.

When `mode` is omitted, manifests carrying `autostart`/`restart` (everything the
original supervisor-era form wrote) resolve **supervised**; bare manifests resolve
**cooperative**.

```
~/.config/services-hub/            (dirs created 0700; fixed .config path)
  services-available/   ← where manifests live (the form writes <stem>.json here)
  services-enabled/     ← a manifest (or symlink) HERE is loaded for observation
  status.json           ← live status snapshot the widget reads (WidgetSharedStore)
  README.md             ← dropped on first run, explains the format
```

`available/` vs `enabled/` is the classic symlink-farm toggle (systemd `*.wants/`,
Apache `a2ensite`): definitions live in one place, a symlink in `enabled/` is what
is monitored, and the source is never mutated. The in-app form writes the source to `services-available/` and links it into `services-enabled/`. **Add from file…** links the existing file in place. The CLI `add`/`import` makes a copy. Neither import path trusts the file.

## Manifest schema

```json
{
  "schema_version": 1,
  "id": "com.example.my-web-server",
  "name": "My Web Server",
  "category": "Servers",
  "cwd": "~/path/to/project",
  "command": "~/path/to/project/.venv/bin/python3",
  "args": ["-m", "http.server", "8000", "--bind", "127.0.0.1"],
  "env": { "LANG": "en_US.UTF-8" },
  "mode": "supervised",
  "autostart": false,
  "restart": "on-failure",
  "stop": { "strategy": "sigterm", "timeout_seconds": 10 },
  "healthcheck": {
    "type": "tcp", "host": "127.0.0.1", "port": 8000,
    "interval_seconds": 5, "timeout_seconds": 2, "start_period_seconds": 15
  }
}
```

| Field | Type | Notes |
|---|---|---|
| `schema_version` | int | Always `1` today. Optional on read (defaults to 1). |
| `id` | string, **required** | Stable unique key. Runtime files and trust are keyed off it. The `name` is cosmetic; the `id` is the identity. |
| `name` | string, **required** | Display name in the popover row. |
| `category` | string | Optional label used by the manifest editor and service classification; it does not create a custom Dashboard section. |
| `open_url` | string, optional | Exact HTTP(S) address for **Open in Browser** (the form’s **Address to open** field). Only absolute `http`/`https` URLs with a host and a valid port are accepted; invalid values are rejected with a field error. Omit to use the automatic address. Editing or duplicating preserves the string exactly. |
| `cwd` | string | Working directory (`~` expanded). |
| `command` | string, **required*** | **Explicit executable path** — never a shell command string. `~` expanded. (*Omitted entirely for `launchd`-backed, `switch` and `observe` items — no process of ours to run.) |
| `args` | string[] | Argument vector, passed verbatim (no shell, no globbing). |
| `env` | object | Extra environment variables for the process. **Values are stored in plaintext in the 0600 manifest file** — use `secret_env` for tokens/keys. |
| `secret_env` | string[] | Env-var **names** whose values live in the macOS **Keychain**, never in this file. Set/updated via the in-app form's *Secrets* field; injected at start (overriding any same-named `env`). A missing secret faults the launch instead of running with a blank credential. |
| `mode` | `supervised` \| `cooperative` | Lifecycle ownership (see *The model*). Optional; when absent, inferred: `autostart`/`restart` present → `supervised`, bare → `cooperative`. Unknown values are rejected with an error naming the unsupported policy. |
| `launchd` | object | **launchd-owned job**: `{ "label": "ai.example.job", "plist": "~/Library/LaunchAgents/….plist" }` (`plist` optional, defaults to `~/Library/LaunchAgents/<label>.plist`). Start = `launchctl kickstart` (or `bootstrap` after a stop), stop = `launchctl bootout` — the process is never spawned or signaled directly, so a `KeepAlive` job's stop actually sticks. Forces **cooperative** mode; `command` is omitted from the file (older builds then refuse the manifest instead of mis-running it). Labels starting with `com.apple.` are refused. |
| `switch` | object | **Shared desired-state switch**: `{ "state_file": "~/Library/Application Support/Owner/state.json", "source": "services-hub" }` (`source` optional). Toggling writes `{"enabled": Bool, "updatedAt": epoch-seconds, "source": String}` to `state_file` (absolute after `~` expansion, parent dirs created) and the *owning app* reacts; liveness stays observed via the normal `healthcheck`. Services Hub owns **no process** — the exec/signal/port-fallback stop paths are structurally unreachable. Forces **cooperative** mode; `command` omitted on disk (older builds refuse); mutually exclusive with `launchd`. This is how cross-app rows like a "network listener on/off" toggle are modeled. |
| `observe` | object | **Read-only monitored item** (what *Add* in the scan sheet writes for a plain listener): `{ "process": "node" }` (`process` optional). Services Hub watches the `healthcheck` and owns **no control channel** — no command, launchd job or switch — so start/stop are structurally no-ops, control opt-in is refused and no trust review is needed. `process` (a kernel process name or executable basename) lets a port check report an unrelated program on the same port as "port in use by another process". Forces **cooperative** mode; `command` omitted on disk (older builds refuse); mutually exclusive with `launchd` and `switch`. |
| `autostart` | bool | Legacy decoding retained; never grants control or migrates old intent. Opt-in establishes false intent; explicit Start is required. App launch resumes new opted-in wanted state only. |
| `restart` | `no` \| `on-failure` \| `always` | **Opted-in supervised only.** When wanted, no owned child remains and health is down, retry after 10, 20, 40, 80, 160 seconds, then fault. `on-failure` and `always` are not exit-code-specific. Off/on resets the budget; budgets are session-local. Ignored for cooperative services. |
| `stop` | object | How to stop it (below). |
| `healthcheck` | object, **required** | How liveness is checked (below). |

### Open in Browser

The service row’s menu in both the main window and menu-bar popover offers
**Open in Browser** when an address can be resolved. `open_url` wins, including
its path, query and fragment. Without an override, an HTTP(S) healthcheck URL
opens its **origin plus `/`** (scheme, host and optional port; no credentials,
health path, query or fragment). Wildcard hosts `0.0.0.0` and `::` become
`127.0.0.1`. Otherwise a TCP healthcheck port opens
`http://<host>:<port>/` on the check's own `host` (`127.0.0.2` opens
`http://127.0.0.2:<port>/`, `::1` opens `http://[::1]:<port>/`; a missing,
wildcard or `localhost` host opens `127.0.0.1`); when resolving several TCP
ports, the lowest wins.
A service with neither a TCP port nor a web address has no Open item.

The optional **Address to open** field shows the automatic address as its
placeholder; clearing it removes the override. Opening uses the default browser
and does not start the service or grant control. Every TCP port is offered:
Services Hub does not guess whether it hosts a dashboard, so a non-web or stopped
listener may show the browser’s connection error.

### `stop`

| Field | Type | Notes |
|---|---|---|
| `strategy` | `sigterm` \| `sigkill` | Signal to send. Default `sigterm`. |
| `timeout_seconds` | number | How long to wait for exit before falling back (clamped 0.1–30). |
| `fallback` | `port` \| `pgrep` | Deprecated, decoded but ignored. Port, pgrep/executable and external-pidfile matches never grant stop authority. |

### `healthcheck`

`type` is one of:

- **`tcp`** — `host` + `port`. Connection acceptance is health only; running additionally requires the recorded owned child to own the local listener. → row is a **Server**, badge shows `:port`.
- **`http`** — `url` + optional `expect_status` (a **single exact** status code, default `200`). The health probe passes only when the response status equals it; this alone is not running/ownership. → **Server**, port parsed from the URL.
- **`pgrep`** — `patterns[]` + `require_all`. Each pattern is matched with `pgrep -f` (a POSIX extended regex against the **full command line**: arguments joined by spaces). In a status round Services Hub first reads your own processes' command lines itself, once per round, and launches `pgrep` only for a pattern none of them matches (for example a root daemon), so the answer is pgrep's either way. So specific patterns for two daemons that share a binary (`foo serve` vs `foo worker`) don't false-match. `require_all` (default `true`) requires every pattern to match; `false` means any. → **Process / daemon**.
- **`pidfile`** — `path`. Process-alive observation only. Stop never consults an external pidfile. → **Process / daemon**.
- **`launchd`** — no keys; needs the manifest's `launchd` block. Up while launchd reports a running pid for that job (read-only `launchctl print`). For launchd jobs that hold no port, such as a Telegram bot or gateway. → **Process / daemon**.
- **`hermes-profile`** — `profile` (a Hermes profile name: `a-z`, `0-9`, `_`, `-`) + optional `hermes_home` (absolute or `~/…`, default `~/.hermes`). One row per Hermes agent: up while `<hermes_home>/gateway_state.json` is a `hermes-gateway` record with `gateway_state: "running"`, its `pid` is alive (`kill(pid, 0)`, no process is launched) and `profile` is in `served_profiles` and not a key of `parked_profiles`. A parked profile is not running (the diagnostics reason is `parked`). For a profile that shared gateway does not serve, a gateway that runs for that profile alone is read from `<hermes_home>/profiles/<profile>/gateway_state.json` the same way; the shared gateway's pid there does not count. A profile the live shared gateway does not serve and that has no `<hermes_home>/profiles/<profile>` folder is not running with the reason `no such Hermes profile`. A missing, unreadable (FIFO, folder, over 1 MiB) or malformed file is not running, with one diagnostics line when that changes. Each file is looked at once per status round and read again only when its device, inode, modification time or size changed. → **Process / daemon**.
  *Standalone-gateway exception:* a record whose `served_profiles` is absent **or empty** serves only the profile whose home holds it: `default` for `<hermes_home>/gateway_state.json`, `<profile>` for `profiles/<profile>/gateway_state.json`. This is how Hermes itself reads a standalone gateway (one gateway process per profile, which publishes no served list). A stale per-profile record (`gateway_state: "stopped"`, `served_profiles: []`) is still not running.
  Installed manifests from before Hermes ran one gateway for several profiles are read the same way, for that profile in the default home: a `pgrep` check with exactly one pattern (whatever its `require_all`), exactly `--profile <name> gateway run` (profile `<name>`) or `hermes_cli.main gateway run` (profile `default`); and a `launchd` check whose `launchd.label` is exactly `ai.hermes.gateway` (profile `default`) or `ai.hermes.gateway-<name>` (profile `<name>`), Hermes' own LaunchAgent labels, as a scan import writes them. That launchd job no longer exists once the profile runs inside the shared gateway. Precedence for `ai.hermes.gateway-<name>`: if `~/.hermes/profiles/<name>` is a folder, the row is profile `<name>`; otherwise (no such folder, a file there, or a folder Services Hub may not look at) it stays a plain `launchd` check exactly as before: its job is queried, Running/Off and the reason (`no matching process or job`) come from launchd, never `no such Hermes profile`. Stock Hermes gives a custom `HERMES_HOME` outside `profiles/` the same label with an 8-hex hash of its path (`ai.hermes.gateway-f16ec4c4`), and that home has no folder under `~/.hermes/profiles/`. The folder is looked at (one read-only `stat`) once per status round and again when the row is drawn. The file is not rewritten: its bytes, trust and fingerprint stay, the editor keeps showing and saving its pgrep pattern or launchd check, and start/stop still use its own command or launchd job. Any other pgrep or launchd check is unchanged.

The status timer ticks approximately every two seconds, but health probes follow
per-service `interval_seconds` (clamped to 2–300 seconds; defaults: 5 seconds for
TCP/HTTP and for `pgrep`/`launchd`/`hermes-profile` (a `launchd` check runs `launchctl print`;
all `pgrep` checks of one round share one in-process read of your own processes and
launch `pgrep` only for a pattern it does not match);
2 seconds for `pidfile`). Observations are cached between probes;
user actions/window opening can force a probe. A probe that finds the same state
as before changes nothing on screen and writes no widget file. For an owned supervised child,
`start_period_seconds` suppresses unhealthy status until that child's kernel launch
time plus the declared grace (default 0). Failed probes still report not running;
successful probes report running immediately. After grace, a failed probe surfaces
a health fault. No grace grants ownership or starts/stops a service.
TCP and HTTP both honor `timeout_seconds` (default 2 seconds,
capped at 5; invalid values fail closed). A refused TCP connect (closed port)
answers at once instead of waiting out the timeout.
One failed TCP/HTTP probe does not flip a running item to not running while its
own listener is still open (or the `lsof` listener lookup itself failed): that
miss is held, and the item is reported as observed only after two failed probes
in a row. A port with no listener, or a listener that belongs to another
program, is reported on the first failed probe. Holding never makes a stopped
item running, never starts, stops or adopts anything. Each held miss, drop
and recovery is written to the diagnostics log with its reason (timed out,
refused, connection error, unexpected HTTP status; listener still open, no
listener, held by another process, lookup failed). A failing health probe
does not prove a process has exited; a live owned child prevents duplicate spawns. An unrelated TCP/HTTP
listener is shown as port in use by another process (unknown), never running/owned.
Remote endpoints and network-only native owner contracts are conservatively unknown.
Pgrep/pidfile liveness also grants no signal authority.

### How rows are grouped

The Dashboard and popover group scan results and manifests into **Favorites**, **Dashboards**, **Gateways & bots**, **Servers & APIs**, **Background jobs** and **System**. A manifest that matches a live scan result uses that result's section. In Manual view you can pick specific rows and put them in your own folders. See [automatic sections](CLI.md#automatic-sections-favorites-and-refresh) for the exact rules.

### Runtime files

Per service, keyed by `fileStem(id)` (sanitized id plus a short hash suffix that
separates common punctuation collisions; not a cryptographic identity):

```
~/.config/services-hub/runtime/                    created 0700
  serviceshub-<stem>.pid                           JSON launch identity + definition fingerprint (0600)
  serviceshub-<stem>.log                           captured stdout/stderr (0600)
  serviceshub-<stem>.pid.fault                     launch-failure reason (0600)
```

New state files (including switch state and the widget snapshot) are published
atomically with mode 0600; newly created parent directories use 0700. Log opens
refuse symlinks, non-regular files and hard links, and repair existing log file modes
to 0600. Legacy global `/tmp` runtime files are neither read nor removed; existing
processes can still be observed through their configured health checks. Captured
service output is not redacted. Opted-in supervised output is capped at 10 MiB
per log, retaining one 10 MiB `.log.1` archive; cooperative output keeps its existing
contract. App-written diagnostics are capped at 1 MiB. Do not print credentials
from a managed service.

Manifest reads/imports are capped at 1 MiB and reject non-regular targets (including
FIFOs); normal enabled-manifest symlinks remain supported.

JSON keys use snake_case; Swift properties use camelCase. Optional fields decode
with defaults (`args: []`, `env: {}`, `secret_env: []`). Only schema version 1 is
supported. Unsupported mode/restart/stop policies are rejected with a clear field
name; durations must be finite and positive (startup grace may be zero). The legacy
`healthcheck.match: "substring"` declaration is accepted; `exact` matching is not
implemented and is rejected rather than silently ignored. Keep identifiers stable and
non-secret; the form permits letters, digits, dots, underscores and hyphens, while
the CLI exposes only its narrower public-ID grammar (see [CLI.md](CLI.md)).

Generation-bound edits/removal quarantine and revalidate the exact enabled entry
and any owned available source before changing it. Same-path/same-ID successors
must not be overwritten or removed by stale completion. Removal preserves
ID-global trust defaults, Keychain secrets and runtime records because an external
same-ID successor may own them; retained secrets can be removed explicitly in the
secret editor. These records do not grant trust/control to changed manifest bytes.

## Security backbone (the part that matters)

1. **`command` is an explicit executable + `args[]`, never a shell string.** No
   `/bin/sh -c`. Enforced in two places by `CommandSafety.isShellCommandString`: the
   in-app form rejects it, and the runtime refuses to launch it (defense in depth).
   The check resolves through `env` and catches the disguises — `sh -lc`, `env sh -c`,
   combined flag clusters like `-cu`, nested `env`, and filesystem shell aliases.
   `env -S` and unsupported env flags fail closed; use an explicit executable and
   argument array instead. This is not a sandbox against custom wrapper executables.
   A shell running a *script file* (`bash deploy.sh`,
   no `-c`) is fine — that's not a command string. Review any script before allowing Services Hub to run it.
2. **Trust plus per-item control opt-in.** A discovered manifest is shown but **cannot run** until you
   review its command and click **Trust**. Trust is the SHA-256 of the file's bytes,
   stored under `service.trust.<id>`; if the file changes out-of-band, it re-prompts.
   Untrusted services cannot receive a start request. (The in-app
   form auto-trusts on save, because the live "Will run" preview *was* the review.)
3. **Discovery never auto-starts.** Dropping in a manifest only adds observation —
   separating "enabled" from "running" the way launchd / systemd / brew all do.
4. **Observed state + transient requests, serial lifecycle.** Start/stop run on a
   serial queue; `running` is discovered by polling, never set on a hunch. A request
   clears when observed or times out with an informational notice. Cooperative
   requests have no retry or persistent enforcement. Every queued action rechecks
   trust, control permission and the exact captured disk generation at execution.
   Supervised starts also recheck wanted intent; queued stops cannot override a
   later on intent. Edits revoke control instead of stopping/restarting processes.
   Process Stop requires the private recorded PID, executable and kernel start time
   from a Services Hub spawn, bound to the manifest definition. These are verified
   before TERM and KILL. Legacy numeric PID files never grant ownership.
5. **Run as the user, never root.** PID `0` is always rejected (`kill(0,…)` would hit
   the whole process group); PID files are written only after a positive PID launches.

## Authoring with an agent

An agent can use the [CLI workflow](CLI.md#agent-workflow-and-lifecycle-semantics) to scan and propose manifests. Review the exact command and arguments before trusting a manifest or letting it control a service.
