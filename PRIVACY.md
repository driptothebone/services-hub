# Privacy

Services Hub has no account system, advertising, analytics, telemetry or automatic
crash reporting. It does not send service manifests, process scans, logs,
preferences or Keychain values to the developer.

## Data the app handles

- During discovery, the app uses local system tools and process APIs to
  find listening ports, process names, executable paths and launchd job labels.
  The full scan stays in memory. Adding a result to monitoring saves a service
  manifest. Picking an unmonitored result for Manual view saves its scan key
  and, when available, its displayed name and section in `my-list.json`,
  alongside any manual folders. Names you set, hidden entries, favorites and
  the choice to show system services are stored in macOS preferences.
- Service manifests contain the commands, arguments, environment settings,
  paths and health checks that you configure. Secret environment values can be
  stored in the macOS login Keychain; manifests then contain only their names.
- To identify web dashboards, discovery makes a bounded, credential-free HTTP request to eligible local listeners. TCP health checks connect to the host and port in the manifest. HTTP health
  checks make an ephemeral GET request to the configured URL, without a cookie
  store, credential store or cache, and stop after reading the response status.
  A remote endpoint can therefore receive your network address and the request.
- If you open a service address, the app gives that HTTP or HTTPS URL to your
  default browser. The browser's privacy behavior then applies.
- A supervised service receives its configured environment, including any
  requested Keychain values. The service's own network and data behavior is
  outside Services Hub.

## Data stored on this Mac

Services Hub creates a private configuration directory for manifests, enabled
manifest links, a widget status snapshot, its same-user control socket, ownership
records, fault records and logs. It also creates a disabled example manifest and
local format instructions on first use.

The widget snapshot contains service identifiers, display names, states and fault
text. The widget reads that local file. The command-line tool communicates with the running app through a local, same-user Unix socket. Optional [machine pairing](docs/LINUX.md) stores the peer address and token in the owner-only `machines.json` file.

Diagnostic logs are bounded. Output from supervised services is kept in private,
rotating local log files and is not redacted, so it may contain sensitive text
printed by those services. A switch-type manifest can also direct Services Hub to
write a small desired-state file at the path named in that manifest.

Trust hashes, control permission, wanted state, display preferences and appearance
settings are stored in standard macOS preferences. Secret values are stored in the
login Keychain when you choose that option.

## Sharing

Services Hub does not upload data to the developer. It contacts listeners for dashboard discovery, endpoints named in health checks, and Linux machines you pair. Pairing uses a bearer token over HTTP, so use a trusted LAN or Tailscale. The Linux peer shares scan results with authorized clients, not manifests or logs. URLs you open and commands you authorize are handled by your browser or the launched process. Local status is shared with the widget and command-line tool.

## Changes and questions

This notice describes the current version. If a future version changes what the app collects or shares, this notice and the release notes change in the same release.

Questions: open an issue on this project's GitHub page.
