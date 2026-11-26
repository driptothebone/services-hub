# Services Hub on Linux — command line and pairing

No UI on Linux: `services-hub` scans this user's listening ports and running
systemd user units (`scan`, `list`, `favorite`), and `serve` lets a paired Mac
show them. Read-only; it never starts or stops anything. Needs Swift 5.9+
(aarch64 or x86_64).

## Install

```sh
swift build -c release && install -Dm755 .build/release/services-hub ~/.local/bin/services-hub
export PATH="$HOME/.local/bin:$PATH"
services-hub scan
```

To share your Linux scan with a Mac over a trusted Tailscale network, create a new token file (0600), then start the listener. For a trusted LAN instead, use `--lan` in place of `--tailscale`.

```sh
services-hub pair --name "My Mac" --yes --token-file token.txt
services-hub serve --tailscale
```

To run the listener in the background at login, stop the foreground listener first and install this optional user unit (use the same network flag):

```sh
mkdir -p ~/.config/systemd/user && cat > ~/.config/systemd/user/services-hub.service <<'EOF'
[Unit]
Description=Services Hub serve (answers paired machines; scans only on request)
[Service]
ExecStart=%h/.local/bin/services-hub serve --tailscale
Restart=on-failure
RestartSec=30
[Install]
WantedBy=default.target
EOF
systemctl --user daemon-reload && systemctl --user enable --now services-hub.service
```

On the Mac, open **Settings › Machines**, enter a display name, the Linux machine’s IP address and the token, then click **Add Machine**. The default port is 7788. For the CLI, securely transfer the token file to the Mac and run `services-hub machine add "Build box" 100.64.0.12 --yes --token-file token.txt`, substituting the Linux machine’s actual IP address. Verify it appears in `services-hub machine list` and remove the temporary token copies on both machines. Do not paste the token into shell arguments, logs or chat.

## What `serve` does

- Listens on `127.0.0.1` always, and on this machine's Tailscale addresses only
  with `--tailscale`, its local-network addresses only with `--lan` (both off by
  default). Repeat `--bind <address>` to restrict non-loopback listeners to specific addresses on networks you enabled. It never binds to `0.0.0.0`. With no explicit binds, an enabled network without an address exits 3 (the optional unit retries after 30 seconds). Port: `--port` (default 7788).
- Serves `GET /v1/scan` with a bearer token in the `Authorization` header on
  every listener including loopback: 401 without a token or with a wrong or
  revoked one (compared in constant time), 403 when the caller is on another
  network than the address it reached, 404/405 otherwise.
- Scans only when asked: no timer and no background work between requests.
- Keeps only each token's SHA-256 (`~/.config/services-hub/paired-clients.json`,
  0600). `services-hub pair list` shows clients; `pair revoke <id>` stops one at
  the next request, no restart needed. `pair` and `revoke` take an exclusive
  lock (`paired-clients.lock`, 0600, beside it) from reading the file to
  replacing it, so overlapping commands never undo each other.
- The token travels over plain HTTP: use it on your LAN or Tailscale only.
  Public addresses and host names are refused on both sides.

## Commands

`scan [--system]`, `list`, `favorite|unfavorite <key>`, `serve`, `pair --name
NAME --yes [--token-file PATH]`, `pair list`, `pair revoke <id>`, `machine add
NAME ADDRESS [--port N] --yes --token-stdin|--token-file PATH`, `machine remove
<id|name>`, `machine list` (asks each paired machine now), `version`,
`commands`, `help`. `--json` gives the macOS command's `services-hub-cli/1`
envelope; exit codes are the same (4: a secret-sharing command without `--yes`).
`pair` and `machine add` share a secret, so they need `--yes`. `pair` emits the new token once or writes it to a new private file. `machine add` reads it from stdin or a file, never from the command line. Listing clients or machines does not reveal tokens.

`scan` rows match the Mac's: same keys, names, sections and dashboard check.
A row's `launchdLabel` (and `unit`) is its systemd user unit. Desktop-session
services (GNOME, PipeWire, D-Bus, portals, snap helpers) are the System section.
Like macOS, only this user's processes are visible.

Linux stores configuration in `$XDG_CONFIG_HOME/services-hub` when that variable is absolute, otherwise `~/.config/services-hub`. For testing, `SERVICES_HUB_HOME_DIRECTORY` sets a separate home containing `.config/services-hub`.

## Building on a Mac

The same package builds on macOS too, as a compile check only: the files in
`Sources/ServicesHubLinux` and `Tests/Linux` are wrapped in `#if os(Linux)`,
so `swift build` / `swift test` there compile the shared core and run
`Tests/Linux/SharedCoreTests.swift`. The Mac's own command line is the app's
bundled `services-hub` ([CLI.md](CLI.md)). `scripts/tests/test_swift_package.py`
checks the guards and runs both commands (`SERVICES_HUB_SWIFT` names `swift`
when it is not on PATH).
