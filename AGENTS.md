# Instructions for agents

## First step, in every session

Open and read the file `AGENTS.local.md` next to this one before you answer or do anything else, also for a small question. It has rules for this computer that you can't guess from this file, and they win where the two differ. No such file? Then carry on. Git ignores it, so never commit it.

Part 1 is for setting up services-hub for a user. Part 2 is for changing the code in this repository.

## Part 1 — Set up or use services-hub

1. **Install** the release as the [README](README.md#install) describes. If macOS blocks it, follow [First-open troubleshooting](README.md#first-open-troubleshooting). Never disable Gatekeeper or remove quarantine.
2. **Use the command.** The app links `services-hub` into `~/.local/bin` when it first starts. Try `services-hub status`, `services-hub list`, `services-hub doctor` and `services-hub scan`. Everything the app does has a command: [docs/CLI.md](docs/CLI.md).
3. **Watching is the default.** Adding a service only observes it. Ask the user before you add one, and show them the exact command it runs.
4. **Control needs the user's yes, twice:** once for `services-hub trust <id> --yes` and once for `services-hub control <id> on --yes`. Never add `--yes` on your own.
5. **Secrets** go in through standard input with `services-hub secret`, never as an argument or in a manifest.

How to write a manifest: [docs/EXTENSIBILITY.md](docs/EXTENSIBILITY.md) and the [examples](examples/README.md).

## Part 2 — Change the code

Work is tracked in GitHub issues: [CONTRIBUTING.md](CONTRIBUTING.md) covers issues, labels, pull requests and releases. Do not add session logs or progress notes to the repository.

### Where things are

- `Sources/ServicesHub`: the macOS app. `Sources/ServicesHubWidget` is its widget and `Sources/ServicesHubCLI` the command.
- `Sources/ServicesHubLinux`: the Linux command, see [docs/LINUX.md](docs/LINUX.md).
- `Tests` and `scripts/tests`: the tests.
- The Mac app is built from `Services Hub.xcodeproj`, so a new Swift file has to be added there too, and to `scripts/release-allowlist.txt`.

### Build and test

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s scripts/tests
bash scripts/test-cooperative.sh
python3 Tests/test_cooperative_wiring.py
```

To build the app without a private signing certificate, see [Build from source](README.md#build-from-source). [docs/BUILD-STORAGE.md](docs/BUILD-STORAGE.md) covers the managed build: never bypass its low-space refusal, and remove its output only after the owner approves the exact plan.

- Building is not permission to install, replace the installed app, publish or clean up. Ask each time.
- Tests never start, stop or change the user's real services.
- Keep the rules in [Safety and ownership](README.md#safety-and-ownership): observe-only by default, no shell strings, and never stop a process services-hub did not start.
