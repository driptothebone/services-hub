#!/usr/bin/env python3
"""Build/run the real Services Hub form with inert state; never install or save.

The visible pass requires explicit desktop approval and a desktop-driver lock.
Run under the storage guard with a 1 GiB reservation. Reuses exact-input builds.
"""
import argparse
import hashlib
import os
from pathlib import Path
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--evidence", required=True, type=Path)
parser.add_argument("--build-only", action="store_true")
parser.add_argument("--visible", action="store_true")
args = parser.parse_args()
root = Path(__file__).resolve().parents[1]
out = args.evidence.resolve()
out.mkdir(parents=True, exist_ok=True)
sources = sorted(p for p in (root / "Sources/ServicesHub").glob("*.swift")
                 if p.name not in {"main.swift", "ServicesHubDiscoveryBridge.swift"})
sources += sorted((root / "Sources/TicToolsTheme").glob("*.swift"))
sources += [root / "tools/ShotDefaults.swift", root / "Tests/ServiceFormMenuHarness/main.swift"]
compiler = subprocess.check_output(["xcrun", "swiftc", "--version"])
digest = hashlib.sha256(compiler)
for path in sources:
    digest.update(str(path.relative_to(root)).encode() + b"\0" + path.read_bytes())
stamp = out / "build.sha256"
binary = out / "service-form-menu-check"
if not binary.exists() or not stamp.exists() or stamp.read_text() != digest.hexdigest():
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-module-name", "ServicesHub",
                    *map(str, sources), "-framework", "Network", "-framework", "Security",
                    "-framework", "SwiftUI", "-framework", "WidgetKit", "-framework", "ServiceManagement",
                    "-o", str(binary)], check=True)
    stamp.write_text(digest.hexdigest())
if not args.build_only:
    env = os.environ.copy()
    env["SERVICES_HUB_HOME_DIRECTORY"] = str(out / "isolated-home")
    env["SERVICES_MENU_EVIDENCE"] = str(out)
    subprocess.run([str(binary)] + (["--visible"] if args.visible else []), env=env,
                   check=True, timeout=45)
