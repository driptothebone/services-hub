#!/usr/bin/env python3
"""Exercise the real tool process; never connect to the user's app."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import unittest

CLI = sys.argv.pop(1) if __name__ == "__main__" and len(sys.argv) > 1 and not sys.argv[1].startswith("-") else None


class StandInApp:
    """An offline stand-in for the app on a private socket (0600, in the test's
    0700 folder): records each request line and answers ok. It has no Keychain
    and runs nothing; the real handler is covered by AppStateLifecycleTests."""

    def __init__(self, path):
        self.requests = []
        self.stopping = False
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(path)
        os.chmod(path, 0o600)
        self.sock.listen(4)
        self.sock.settimeout(0.2)
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def serve(self):
        while not self.stopping:
            try:
                connection, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            with connection:
                data = b""
                while not data.endswith(b"\n"):
                    chunk = connection.recv(4096)
                    if not chunk:
                        break
                    data += chunk
                request = json.loads(data)
                self.requests.append(request)
                reply = {"schema": "services-hub-cli/1", "command": request["command"], "ok": True,
                         "result": {"name": request.get("secretName"), "stored": request.get("action") == "set",
                                    "manifestChanged": False, "processAction": "none"}}
                connection.sendall(json.dumps(reply).encode() + b"\n")

    def close(self):
        if self.stopping:
            return
        self.stopping = True
        self.sock.close()
        self.thread.join(timeout=2)


class CLITests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        global CLI
        if CLI is None:
            cls.build = tempfile.TemporaryDirectory(prefix="cli-test-build-", dir=str(Path(os.environ["TMPDIR"]).resolve()))
            cls.addClassCleanup(cls.build.cleanup)
            CLI = str(Path(cls.build.name) / "services-hub")
            root = Path(__file__).resolve().parents[1]
            sources = ["ControlProtocol.swift", "ControlSocket.swift", "Paths.swift", "WidgetSharedStore.swift", "CLILink.swift"]
            subprocess.run(["xcrun", "swiftc", *(str(root / "Sources/ServicesHub" / p) for p in sources),
                            str(root / "Sources/ServicesHubCLI/main.swift"), "-o", CLI], check=True, timeout=90)

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="cli-", dir=str(Path(os.environ["TMPDIR"]).resolve()))
        self.addCleanup(self.temp.cleanup)
        # A private home too: `cli` reads and writes ~/.local/bin and the
        # removal memory under it, never the real ones.
        self.home = Path(self.temp.name) / "home"
        self.home.mkdir()
        self.env = dict(os.environ, SERVICES_HUB_CONTROL_SOCKET=str(Path(self.temp.name) / "s"),
                        SERVICES_HUB_HOME_DIRECTORY=str(self.home))

    def run_cli(self, *args):
        return subprocess.run([CLI, *args], env=self.env, text=True, capture_output=True, timeout=6)

    def test_offline_envelopes(self):
        for command in ("version", "commands", "--help", "--version", "help"):
            p = self.run_cli(command, "--json")
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertEqual(p.stderr, "")
            value = json.loads(p.stdout)
            self.assertEqual(value["schema"], "services-hub-cli/1")
            self.assertTrue(value["ok"])
            self.assertIn("result", value)
            self.assertNotIn("error", value)

    def test_unavailable_all_app_commands(self):
        for args in (("open",), ("status",), ("list",), ("doctor",), ("show", "org.example.worker")):
            p = self.run_cli(*args, "--json")
            self.assertEqual(p.returncode, 3)
            self.assertEqual(p.stderr, "")
            value = json.loads(p.stdout)
            self.assertEqual(value["error"]["exit"], 3)
            self.assertIn("Open Services Hub", value["error"]["message"])
            self.assertNotIn(self.temp.name, p.stdout)

    def test_invalid_arguments_never_echo(self):
        for args in (("open", "extra"), ("start", "secret-value"), ("show",), ("list", "--all"), ("status", "--json", "--json"), ("show", "/private/path")):
            p = self.run_cli(*args, *(() if "--json" in args else ("--json",)))
            self.assertEqual(p.returncode, 2)
            self.assertEqual(p.stderr, "")
            value = json.loads(p.stdout)
            self.assertFalse(value["ok"])
            self.assertIn("command", value)
            self.assertNotIn("sensitive-value", p.stdout)
            self.assertNotIn("/private/path", p.stdout)

    def test_mutations_require_app_and_emit_json(self):
        for args in (("add", "/fixture/manifest.json"), ("import", "/fixture/manifest.json"),
                     ("remove", "org.example.worker"), ("start", "org.example.worker"),
                     ("stop", "org.example.worker"), ("control", "org.example.worker", "off"),
                     ("control", "org.example.worker", "on", "--yes")):
            p = self.run_cli(*args)
            self.assertEqual(p.returncode, 3)
            self.assertEqual(json.loads(p.stdout)["error"]["code"], "not_running")
            self.assertEqual(p.stderr, "")
        for args in (("control", "org.example.worker", "on", "--confirm"), ("control", "org.example.worker", "off", "--yes")):
            p = self.run_cli(*args)
            self.assertEqual(p.returncode, 2, args)
            self.assertEqual(json.loads(p.stdout)["error"]["code"], "usage")

    def test_control_on_without_yes_is_refused_offline_with_exit_4(self):
        # #31: control on grants control, so it needs --yes like trust.
        for extra in ((), ("--json",)):
            p = self.run_cli("control", "org.example.worker", "on", *extra)
            self.assertEqual(p.returncode, 4, (p.stdout, p.stderr))
            self.assertEqual(p.stderr, "")
            value = json.loads(p.stdout)
            self.assertEqual(value["command"], "control")
            self.assertEqual(value["error"]["code"], "confirmation_required")
            self.assertEqual(value["error"]["exit"], 4)
            self.assertIn("this grants control: check with the user first", value["error"]["message"])
        # Refused before the socket.
        self.assertFalse((Path(self.temp.name) / "s").exists())
        help_text = " ".join(self.run_cli("--help").stdout.split())
        self.assertIn("control <id> on --yes", help_text)
        self.assertIn("this grants control: check with the user first", help_text)
        self.assertNotIn("--confirm", help_text)
        commands = {c["command"]: c for c in json.loads(self.run_cli("commands", "--json").stdout)["result"]["commands"]}
        self.assertTrue(commands["control"]["confirmation"])
        self.assertIn("--yes", commands["control"]["options"])
        self.assertNotIn("--confirm", commands["control"]["options"])

    def test_scan_and_curation_need_the_app(self):
        for args in (("add", "--scan", "port-8080-node"), ("hide", "port-8080-node"), ("unhide", "org.example.worker"),
                     ("rename", "port-8080-node", "Open WebUI"), ("rename", "org.example.worker", "--clear")):
            p = self.run_cli(*args)
            self.assertEqual(p.returncode, 3, args)
            self.assertEqual(json.loads(p.stdout)["error"]["code"], "not_running")
            self.assertEqual(p.stderr, "")
        p = self.run_cli("scan", "--system", "--json")
        self.assertEqual(p.returncode, 3)
        self.assertEqual(json.loads(p.stdout)["command"], "scan")

    def test_sections_favorites_and_refresh_need_the_app(self):
        # #28: favorite/unfavorite/settings are mutations (always JSON); refresh is not.
        for args in (("favorite", "port-8080-node"), ("unfavorite", "org.example.worker"), ("settings",),
                     ("settings", "auto-refresh", "off"), ("settings", "auto-refresh", "15m")):
            p = self.run_cli(*args)
            self.assertEqual(p.returncode, 3, args)
            self.assertEqual(json.loads(p.stdout)["error"]["code"], "not_running")
            self.assertEqual(p.stderr, "")
        p = self.run_cli("refresh", "--json")
        self.assertEqual(p.returncode, 3)
        self.assertEqual(json.loads(p.stdout)["command"], "refresh")
        p = self.run_cli("refresh")
        self.assertEqual((p.returncode, p.stdout), (3, ""))
        for args in (("favorite",), ("favorite", "sensitive-value/x"), ("refresh", "--all"),
                     ("settings", "auto-refresh"), ("settings", "auto-refresh", "2m"), ("settings", "theme", "blue")):
            p = self.run_cli(*args, "--json")
            self.assertEqual(p.returncode, 2, args)
            self.assertNotIn("sensitive-value", p.stdout)
        commands = {c["command"]: c for c in json.loads(self.run_cli("commands", "--json").stdout)["result"]["commands"]}
        self.assertEqual(commands["favorite"]["arguments"], ["id|key"])
        self.assertTrue(commands["unfavorite"]["mutation"] and commands["settings"]["mutation"])
        self.assertFalse(commands["refresh"]["mutation"])
        self.assertEqual(commands["settings"]["arguments"][1], "value")
        self.assertIn("auto-refresh", commands["settings"]["arguments"][0].split("|"))

    # --- #31: trust/untrust --yes, edit, quit, every setting, cli link ---

    WARNING = "this lets the tool start and stop this service: check with the user first"

    def test_trust_without_yes_is_refused_offline_with_exit_4(self):
        for command in ("trust", "untrust"):
            for extra in ((), ("--json",)):
                p = self.run_cli(command, "org.example.worker", *extra)
                self.assertEqual(p.returncode, 4, (command, p.stdout, p.stderr))
                self.assertEqual(p.stderr, "")
                value = json.loads(p.stdout)  # a mutation: always JSON
                self.assertEqual(value["command"], command)
                self.assertEqual(value["error"]["code"], "confirmation_required")
                self.assertEqual(value["error"]["exit"], 4)
                self.assertIn("check with the user first", value["error"]["message"])
        self.assertIn(self.WARNING, json.loads(self.run_cli("trust", "org.example.worker").stdout)["error"]["message"])
        # Refused before the socket: even an app that is not there is not asked.
        self.assertFalse((Path(self.temp.name) / "s").exists())
        for command in ("trust", "untrust"):
            p = self.run_cli(command, "org.example.worker", "--yes")
            self.assertEqual(p.returncode, 3, command)
            self.assertEqual(json.loads(p.stdout)["error"]["code"], "not_running")

    def test_trust_help_says_check_with_the_user(self):
        for args in (("--help",), ("trust", "--help"), ("untrust", "--help")):
            p = self.run_cli(*args)
            self.assertEqual(p.returncode, 0, args)
            self.assertIn(self.WARNING, " ".join(p.stdout.split()), args)
            self.assertIn("trust <id> --yes", p.stdout)
        commands = {c["command"]: c for c in json.loads(self.run_cli("commands", "--json").stdout)["result"]["commands"]}
        for name in ("trust", "untrust"):
            self.assertTrue(commands[name]["confirmation"] and commands[name]["mutation"])
            self.assertIn("--yes", commands[name]["options"])
        self.assertTrue(commands["cli"]["offline"])
        self.assertFalse(commands["quit"]["offline"])

    def test_trust_usage_errors_never_echo(self):
        for args in (("trust",), ("trust", "org.example.worker", "--confirm"), ("trust", "sensitive-value/x", "--yes"),
                     ("untrust", "org.example.worker", "--yes", "extra"), ("edit", "org.example.worker"),
                     ("edit", "sensitive-value/x", "/fixture/m.json"), ("quit", "now"), ("cli", "frobnicate"),
                     ("settings", "show-in-dock", "yes"), ("settings", "sensitive-value", "on")):
            p = self.run_cli(*args, "--json")
            self.assertEqual(p.returncode, 2, args)
            self.assertNotIn("sensitive-value", p.stdout)

    def test_new_app_commands_need_the_app(self):
        for args in (("edit", "org.example.worker", "/fixture/manifest.json"), ("quit",), ("settings", "theme", "standard"),
                     ("settings", "accent", "system"), ("settings", "crt-sweep", "off"), ("settings", "menu-bar-icon-colour", "off"),
                     ("settings", "show-in-dock", "on"), ("settings", "show-in-menu-bar", "off"), ("settings", "show-system", "on"),
                     ("settings", "launch-at-login", "on")):
            p = self.run_cli(*args, "--json")
            self.assertEqual(p.returncode, 3, args)
            self.assertEqual(json.loads(p.stdout)["error"]["code"], "not_running")

    def cli_json(self, *args, cli=None):
        p = subprocess.run([cli or CLI, "cli", *args, "--json"], env=self.env, text=True, capture_output=True, timeout=6)
        return p, json.loads(p.stdout)

    def fake_app(self, name, identifier="com.local.servicesapp", executable=None):
        app = Path(self.temp.name) / "Applications" / name
        helpers = app / "Contents" / "Helpers"
        helpers.mkdir(parents=True)
        if identifier is not None:
            (app / "Contents" / "Info.plist").write_text(
                '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict>'
                f"<key>CFBundleIdentifier</key><string>{identifier}</string></dict></plist>\n")
        helper = helpers / "services-hub"
        helper.write_bytes(Path(executable).read_bytes() if executable else b"#!/bin/sh\n")
        helper.chmod(0o755)
        return helper

    def test_cli_link_status_works_without_the_app(self):
        link = self.home / ".local" / "bin" / "services-hub"
        p, value = self.cli_json()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(value["command"], "cli")
        self.assertEqual(value["result"]["state"], "missing")
        self.assertEqual(value["result"]["link"], str(link))
        self.assertFalse(value["result"]["removedByUser"])
        self.assertIsNone(value["result"]["helper"], "a standalone build has no bundled helper")
        # A standalone build never links itself and creates nothing.
        p, value = self.cli_json("install")
        self.assertEqual((p.returncode, value["error"]["code"]), (5, "no_bundled_helper"))
        self.assertFalse((self.home / ".local").exists())
        # Human output by default.
        p = subprocess.run([CLI, "cli", "status"], env=self.env, text=True, capture_output=True, timeout=6)
        self.assertEqual(p.returncode, 0)
        self.assertIn("state: missing", p.stdout)

    def test_cli_link_foreign_files_are_left_alone(self):
        link = self.home / ".local" / "bin" / "services-hub"
        link.parent.mkdir(parents=True)
        link.write_text("mine\n")
        p, value = self.cli_json("remove")
        self.assertEqual((p.returncode, value["error"]["code"]), (5, "link_refused"))
        self.assertEqual(link.read_text(), "mine\n")
        self.assertFalse((self.home / ".config" / "services-hub" / "cli-link-removed").exists())
        link.unlink()
        other = self.fake_app("Other.app", identifier="org.example.other")
        link.symlink_to(other)
        p, value = self.cli_json("remove")
        self.assertEqual((p.returncode, value["error"]["code"]), (5, "link_refused"))
        self.assertEqual(os.readlink(link), str(other))
        self.assertEqual(self.cli_json()[1]["result"]["state"], "foreign_link")

    def test_bundled_cli_installs_removes_and_remembers(self):
        helper = self.fake_app("Services Hub.app", executable=CLI)
        link = self.home / ".local" / "bin" / "services-hub"
        p, value = self.cli_json("install", cli=str(helper))
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertEqual(value["result"]["state"], "installed")
        self.assertEqual(os.readlink(link), str(helper))
        self.assertEqual(value["result"]["helper"], str(helper))
        # Through the link, the CLI still knows it is the bundled one.
        p, value = self.cli_json(cli=str(link))
        self.assertEqual(value["result"]["state"], "installed")
        self.assertIn(value["result"]["onPath"], (True, False))
        p, value = self.cli_json("remove", cli=str(helper))
        self.assertEqual((p.returncode, value["result"]["state"], value["result"]["removedByUser"]), (0, "missing", True))
        self.assertFalse(link.exists() or link.is_symlink())
        marker = self.home / ".config" / "services-hub" / "cli-link-removed"
        self.assertEqual(marker.stat().st_mode & 0o777, 0o600)
        p, value = self.cli_json("install", cli=str(helper))
        self.assertEqual((value["result"]["state"], value["result"]["removedByUser"]), ("installed", False))
        self.assertFalse(marker.exists())
        # A working link to another copy of Services Hub is replaced by install.
        other = self.fake_app("old/Services Hub.app")
        link.unlink()
        link.symlink_to(other)
        self.assertEqual(self.cli_json(cli=str(helper))[1]["result"]["state"], "other_copy")
        self.assertEqual(self.cli_json("install", cli=str(helper))[1]["result"]["state"], "installed")
        self.assertEqual(os.readlink(link), str(helper))
        self.assertEqual(sorted(os.listdir(link.parent)), ["services-hub"])

    # --- #31: secret set|remove (the editor's Keychain field as a command) ---

    # Synthetic values only; the stand-in app below never touches a Keychain.
    VALUE = "synthetic-value-one-5c1"
    OTHER = "synthetic-value-two-8e7"

    def stand_in(self):
        app = StandInApp(str(Path(self.temp.name) / "s"))
        self.addCleanup(app.close)
        return app

    def run_secret(self, *args, stdin="", timeout=6):
        data = stdin if isinstance(stdin, bytes) else stdin.encode()
        p = subprocess.run([CLI, "secret", *args], env=self.env, input=data, capture_output=True, timeout=timeout)
        return p.returncode, p.stdout.decode(errors="replace"), p.stderr.decode(errors="replace")

    def assert_quiet(self, *outputs):
        for output in outputs:
            for value in (self.VALUE, self.OTHER):
                self.assertNotIn(value, output)

    def test_secret_without_yes_is_refused_before_stdin_and_socket(self):
        app = self.stand_in()
        for action in ("set", "remove"):
            for extra in ((), ("--json",)):
                code, out, err = self.run_secret("org.example.worker", action, "BOT_TOKEN", *extra, stdin=self.VALUE + "\n")
                self.assertEqual(code, 4, (action, out, err))
                self.assertEqual(err, "")
                value = json.loads(out)  # a mutation: always JSON
                self.assertEqual((value["command"], value["error"]["code"], value["error"]["exit"]), ("secret", "confirmation_required", 4))
                self.assertIn("check with the user first", value["error"]["message"])
                self.assertIn("Nothing was read or changed", value["error"]["message"])
                self.assert_quiet(out, err)
            # Refused before stdin is read: an open pipe nobody writes to does not hold the command up.
            process = subprocess.Popen([CLI, "secret", "org.example.worker", action, "BOT_TOKEN"], env=self.env, stdin=subprocess.PIPE,
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                self.assertEqual(process.wait(timeout=5), 4, action)
            finally:
                if process.poll() is None:
                    process.kill()
                # communicate() closes stdin itself; closing it first raises
                # "flush of closed file" on macOS's Python 3.9.
                process.communicate()
        self.assertEqual(app.requests, [], "a refusal sends nothing to the app")

    def test_secret_set_replace_and_remove_send_the_value_over_the_socket_only(self):
        app = self.stand_in()
        base = {"schema": "services-hub-control/1", "command": "secret", "id": "org.example.worker", "secretName": "BOT_TOKEN", "confirm": True}
        outputs = []
        for stdin, expected in ((self.VALUE + "\n", self.VALUE), (self.OTHER + "\r\n", self.OTHER), (self.VALUE, self.VALUE)):
            code, out, err = self.run_secret("org.example.worker", "set", "BOT_TOKEN", "--yes", stdin=stdin)
            outputs += [out, err]
            self.assertEqual((code, err), (0, ""), out)
            self.assertEqual(json.loads(out)["command"], "secret")
            self.assertEqual(app.requests[-1], {**base, "action": "set", "secretValue": expected},
                             "set and replace are the same request; one trailing newline is dropped")
        code, out, err = self.run_secret("org.example.worker", "remove", "BOT_TOKEN", "--yes", stdin="")
        outputs += [out, err]
        self.assertEqual((code, err), (0, ""), out)
        self.assertEqual(app.requests[-1], {**base, "action": "remove"}, "remove sends no value")
        self.assertEqual(len(app.requests), 4)
        self.assert_quiet(*outputs)
        # A value is never an argument: nothing is sent, nothing echoed.
        for args in (("org.example.worker", "set", "BOT_TOKEN", self.VALUE, "--yes"), ("org.example.worker", "set", f"BOT_TOKEN={self.VALUE}", "--yes"),
                     ("org.example.worker", "set", "BOT_TOKEN", "--yes", self.VALUE)):
            code, out, err = self.run_secret(*args, stdin=self.OTHER)
            self.assertEqual(code, 2, args)
            self.assertEqual(json.loads(out)["error"]["code"], "usage")
            self.assert_quiet(out, err)
        self.assertEqual(len(app.requests), 4, "a usage error sends nothing")

    def test_secret_value_rules_and_failures_never_echo(self):
        app = self.stand_in()
        for stdin in (b"", b"\n", b"first\nsecond\n", b"tab\there\n", b"\xff\xfe\n", b"x" * 2049, (self.VALUE + "\n" + self.OTHER + "\n").encode()):
            code, out, err = self.run_secret("org.example.worker", "set", "BOT_TOKEN", "--yes", stdin=stdin)
            self.assertEqual((code, json.loads(out)["error"]["code"], err), (2, "secret_input", ""), stdin[:12])
            self.assertIn("Nothing was changed", json.loads(out)["error"]["message"])
            self.assert_quiet(out, err)
        self.assertEqual(app.requests, [], "an unusable value is never sent")
        # The largest value still goes through.
        code, out, err = self.run_secret("org.example.worker", "set", "BOT_TOKEN", "--yes", stdin="x" * 2048 + "\n")
        self.assertEqual((code, err), (0, ""), out)
        self.assertEqual(len(app.requests[-1]["secretValue"]), 2048)
        app.close()
        # No app: not running (exit 3), still no value in any output.
        for args in (("set", "BOT_TOKEN", "--yes"), ("remove", "BOT_TOKEN", "--yes")):
            code, out, err = self.run_secret("org.example.worker", *args, stdin=self.VALUE + "\n")
            self.assertEqual((code, json.loads(out)["error"]["code"], err), (3, "not_running", ""), args)
            self.assert_quiet(out, err)

    def test_secret_usage_errors_never_echo(self):
        app = self.stand_in()
        for args in (("org.example.worker",), ("org.example.worker", "set"), ("org.example.worker", "get", "BOT_TOKEN", "--yes"),
                     ("org.example.worker", "set", "1BAD", "--yes"), ("org.example.worker", "set", "a-b", "--yes"),
                     ("org.example.worker", "set", "A" * 65, "--yes"), ("/private/path", "set", "BOT_TOKEN", "--yes"),
                     ("sensitive-value/x", "remove", "BOT_TOKEN", "--yes"), ("org.example.worker", "remove", "BOT_TOKEN", "-y")):
            code, out, err = self.run_secret(*args, "--json", stdin=self.VALUE)
            self.assertEqual(code, 2, args)
            self.assertNotIn("sensitive-value", out)
            self.assertNotIn("/private/path", out)
            self.assert_quiet(out, err)
        self.assertEqual(app.requests, [])

    def test_secret_is_in_the_catalogue_and_help(self):
        commands = {c["command"]: c for c in json.loads(self.run_cli("commands", "--json").stdout)["result"]["commands"]}
        entry = commands["secret"]
        self.assertTrue(entry["mutation"] and entry["confirmation"] and entry["secrets"] and not entry["offline"])
        self.assertEqual(entry["arguments"], ["id", "set|remove", "NAME"])
        self.assertIn("--yes", entry["options"])
        # secret (#31) and machine (#28 phase 3 pairing) both carry secret input.
        self.assertEqual(sorted(name for name, c in commands.items() if c["secrets"]), ["machine", "secret"])
        for args in (("--help",), ("secret", "--help")):
            p = self.run_cli(*args)
            self.assertEqual(p.returncode, 0, args)
            text = " ".join(p.stdout.split())
            self.assertIn("secret <id> set <NAME> --yes", text)
            self.assertIn("secret <id> remove <NAME> --yes", text)
            self.assertIn("read from stdin only (never an argument, never printed)", text)

    def test_manual_mode_and_folders_need_the_app(self):
        # #28 phase 2: mode/pick/unpick/folder/move are mutations (always JSON).
        for args in (("mode",), ("mode", "manual"), ("mode", "automatic"), ("pick", "port-8080-node"),
                     ("unpick", "org.example.worker"), ("folder", "create", "TOOLS"), ("folder", "create", "Home lab"),
                     ("folder", "rename", "TOOLS", "Tools stack"), ("folder", "delete", "TOOLS"),
                     ("folder", "up", "TOOLS"), ("folder", "down", "TOOLS"),
                     ("move", "port-8080-node", "TOOLS"), ("move", "org.example.worker", "auto")):
            p = self.run_cli(*args)
            self.assertEqual(p.returncode, 3, args)
            self.assertEqual(json.loads(p.stdout)["error"]["code"], "not_running")
            self.assertEqual(p.stderr, "")
        for args in (("mode", "grid"), ("pick",), ("pick", "sensitive-value/x"), ("unpick", "a", "b"),
                     ("folder", "make", "TOOLS"), ("folder", "create"), ("folder", "rename", "TOOLS"),
                     ("folder", "create", "api_key=sensitive-value"), ("folder", "create", "-x"),
                     ("move", "port-8080-node"), ("move", "/private/path", "TOOLS")):
            p = self.run_cli(*args, "--json")
            self.assertEqual(p.returncode, 2, args)
            self.assertNotIn("sensitive-value", p.stdout)
            self.assertNotIn("/private/path", p.stdout)
        commands = {c["command"]: c for c in json.loads(self.run_cli("commands", "--json").stdout)["result"]["commands"]}
        self.assertEqual(commands["mode"]["arguments"], ["automatic|manual"])
        self.assertEqual(commands["pick"]["arguments"], ["id|key"])
        self.assertEqual(commands["move"]["arguments"], ["id|key", "folder|auto"])
        self.assertTrue(all(commands[name]["mutation"] for name in ("mode", "pick", "unpick", "folder", "move")))
        self.assertIn("folder rename <name> <new-name>", self.run_cli("--help").stdout)

    def test_curation_usage_errors_never_echo(self):
        for args in (("rename", "port-8080-node", "api_key=sensitive-value"), ("scan", "--everything"),
                     ("add", "--scan", "/private/path"), ("hide", "sensitive-value/x")):
            p = self.run_cli(*args, "--json")
            self.assertEqual(p.returncode, 2, args)
            self.assertNotIn("sensitive-value", p.stdout)
            self.assertNotIn("/private/path", p.stdout)

    def test_catalogue_lists_scan_and_curation(self):
        value = json.loads(self.run_cli("commands", "--json").stdout)
        commands = {c["command"]: c for c in value["result"]["commands"]}
        for name in ("open", "scan", "hide", "unhide", "rename"):
            self.assertIn(name, commands)
        self.assertIn("--system", commands["scan"]["options"])
        self.assertFalse(commands["scan"]["mutation"])
        self.assertTrue(commands["rename"]["mutation"])
        self.assertIn("--scan", commands["add"]["options"])
        self.assertEqual(json.loads(self.run_cli("version", "--json").stdout)["result"]["cli"], "1.3.19")

    def test_human_output(self):
        p = self.run_cli("--help")
        self.assertEqual(p.returncode, 0)
        self.assertIn("Usage:", p.stdout)
        self.assertFalse(p.stdout.startswith("{"))
        p = self.run_cli("status")
        self.assertEqual(p.returncode, 3)
        self.assertEqual(p.stdout, "")
        self.assertIn("Open Services Hub", p.stderr)


if __name__ == "__main__":
    unittest.main()
