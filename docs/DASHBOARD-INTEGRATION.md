# Dashboard integration: Services Hub discovery bridge

Services Hub owns service discovery. A dashboard must not inspect manifests, status files, launch-agent files, process arguments, environment values, logs, or private app state to recreate it.

## Bundled helper

A built app contains the executable at:

```text
Services Hub.app/Contents/Helpers/ServicesHubDiscoveryBridge
```

The helper does not open or activate Services Hub, bind a network socket, write files, request elevation, use `sudo`, or control services. It accepts one bounded request on standard input and emits one bounded response on standard output. Invocation is an explicit user action in the dashboard UI; dashboards must not poll or run it on startup.

## Protocol v1

Input is UTF-8 JSON, at most **4 KiB**. Close stdin after the request; the helper
rejects oversized input immediately and requires EOF within two seconds:

```json
{"schemaVersion":1,"product":"services-hub","request":"scan"}
```

Only that exact schema/product/request tuple is accepted. Invalid input produces a JSON response with `error: "invalid_request"` and exits **64**. A successful scan exits **0**. An internal encoding failure exits **70**. Callers must treat a nonzero exit, malformed JSON, an unknown schema/product, or a response over **128 KiB** as unavailable; never retry aggressively or fall back to private-file scraping.

Successful output is UTF-8 JSON:

```json
{
  "schemaVersion": 1,
  "product": "services-hub",
  "results": [
    {
      "id": "stable source/name key",
      "name": "sanitized label",
      "source": "User launch agent",
      "classification": "observation_only",
      "reason": "sanitized explanation",
      "group": "web",
      "system": false,
      "endpoints": [{"proto": "tcp", "address": "127.0.0.1", "port": 8080}],
      "pid": 4242,
      "process": "node",
      "app": "Example App",
      "launchdLabel": "org.example.job"
    }
  ],
  "error": null
}
```

Unknown additive fields may be ignored within schema version 1. Do not retain or log raw payloads beyond the reduced view model needed to display results.

## Scan limits and classification

The scan is port-first. `group`, `system`, `endpoints`, `pid`, `process`,
`app` and `launchdLabel` are **additive** v1 fields (older payloads without them
still decode). Sources, all fixed read-only argv with a two-second deadline and a
256 KiB output cap each: listening TCP sockets and non-ephemeral UDP sockets
(`lsof -nP +c 0 -iTCP -sTCP:LISTEN -FpcPn`, the same with `-iUDP`; connected UDP
and ports from 49152 up are client traffic and dropped), `launchctl list` (PID,
status, label) and the *names* of user launch-agent plists. One row per process
keeps every socket: protocol, bind address and port. A listener is attributed to a
launchd job when the job's pid is the listener or one of its ancestors (bounded
parent walk). GUI apps' per-launch `application.*` jobs are never listed or used as
names. The executable path is read only to derive a basename, the enclosing
`.app` name (main executable only) and the system flag; the path itself, argv,
environment values and plist bodies are never read or returned. Names are bounded
to 120 characters; empty and secret/token/password/key-shaped names are omitted.
Rows sort user-first (web, bots, other) with system rows last; the scan keeps up to
400 rows and the helper trims from the end to stay under its response cap.

- **group** — `web` (TCP listener: dashboards and local servers), `bots`
  (Hermes, Telegram, gateway or bot names) or `other` (UDP-only, portless jobs).
- **system** — Apple/system: an executable under `/System`, `/usr/libexec`,
  `/usr/sbin`, `/usr/bin`, `/sbin`, `/bin`, `/Library/Apple` or an Apple label.
  Services Hub hides these unless the user turns on Show system.
- **id** — a stable key across rescans (`job-<label>`, `port-<port>-<process>`,
  `udp-<port>-<process>`), never a PID. A TCP listener bound to one address
  carries it (`port-<port>-<address>-<process>`); a wildcard bind does not.
- **classification** — `protected_system` for system rows, `potentially_importable`
  for portless user launchd jobs, `observation_only` for listeners (Hermes gateways
  included: visible, never auto-controlled). `manageable` stays reserved.

Opening the Services Hub sheet is inert: discovery runs only when the user clicks **Scan**. The sheet's **Add** writes a read-only monitored item (observe-only, or a launchd item whose control still needs review and an explicit opt-in); it has no Trust-for-control, Start, Stop or control action. Discovery output is not authorization to manage anything.
