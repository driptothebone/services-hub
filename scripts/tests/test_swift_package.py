"""#40: plain `swift build` and `swift test` stay green on macOS and Linux.

The Linux command line (Package.swift) once compiled its Glibc-only files on
the Mac too and broke `swift build` there without anyone noticing, because the
Mac checks only build the Xcode project. Two guards:

- static, every platform: each Linux-only Swift file is wrapped in
  `#if os(Linux)`, and Package.swift keeps `-warnings-as-errors` Linux-only;
- real, wherever a Swift toolchain is found (always on the Mac, where a
  missing one fails): `swift build` and `swift test` in a throwaway scratch
  path, with a scratch services-hub home.

`SERVICES_HUB_SWIFT` names the `swift` binary when it is not on PATH.
"""
import os
from pathlib import Path
import platform
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
LINUX_ONLY = ("Sources/ServicesHubLinux", "Sources/ServicesHubLinuxMain", "Tests/Linux")
# The one file of Tests/Linux that runs on every platform.
EVERY_PLATFORM = {"Tests/Linux/SharedCoreTests.swift"}


def unguarded_files(root):
    """Linux-only Swift files whose first directive is not `#if os(Linux)` or
    whose last line is not its `#endif`."""
    found = []
    for folder in LINUX_ONLY:
        for path in sorted((root / folder).rglob("*.swift")):
            relative = path.relative_to(root).as_posix()
            if relative in EVERY_PLATFORM:
                continue
            lines = [line.strip() for line in path.read_text().splitlines()]
            code = [line for line in lines if line and not line.startswith("//")]
            if not code or code[0] != "#if os(Linux)" or code[-1] != "#endif":
                found.append(relative)
    return found


def swift_binary():
    named = os.environ.get("SERVICES_HUB_SWIFT")
    if named:
        return named
    return shutil.which("swift")


class LinuxOnlySourcesTests(unittest.TestCase):
    def test_every_linux_only_file_is_guarded(self):
        self.assertEqual(unguarded_files(ROOT), [])

    def test_guard_check_finds_an_unguarded_file(self):
        with tempfile.TemporaryDirectory() as directory:
            temp = Path(directory)
            for folder in LINUX_ONLY:
                (temp / folder).mkdir(parents=True)
            (temp / "Sources/ServicesHubLinux/Guarded.swift").write_text(
                "// note\n#if os(Linux)\nimport Glibc\n#endif\n")
            (temp / "Sources/ServicesHubLinux/Bare.swift").write_text("import Glibc\n")
            (temp / "Tests/Linux/Open.swift").write_text("#if os(Linux)\nimport XCTest\n")
            (temp / "Tests/Linux/SharedCoreTests.swift").write_text("import XCTest\n")
            self.assertEqual(unguarded_files(temp),
                             ["Sources/ServicesHubLinux/Bare.swift", "Tests/Linux/Open.swift"])

    def test_package_keeps_strict_warnings_linux_only(self):
        package = (ROOT / "Package.swift").read_text()
        self.assertIn('.unsafeFlags(["-warnings-as-errors"], .when(platforms: [.linux]))', package)
        self.assertNotIn('.unsafeFlags(["-warnings-as-errors"])]', package)
        self.assertIn("platforms: [.macOS(.v14)]", package)
        self.assertTrue((ROOT / "Tests/Linux/SharedCoreTests.swift").exists())


class SwiftPackageBuildTests(unittest.TestCase):
    def test_swift_build_and_test_pass(self):
        swift = swift_binary()
        if swift is None:
            if platform.system() == "Darwin":
                self.fail("no `swift` on PATH: the Mac check of #40 cannot run")
            self.skipTest("no Swift toolchain here (set SERVICES_HUB_SWIFT)")
        with tempfile.TemporaryDirectory(prefix="services-hub-swiftpm-") as directory:
            scratch = Path(directory)
            (scratch / "home").mkdir()
            (scratch / "tmp").mkdir()
            env = dict(os.environ, TMPDIR=str(scratch / "tmp"),
                       SERVICES_HUB_HOME_DIRECTORY=str(scratch / "home"))
            for verb in ("build", "test"):
                result = subprocess.run(
                    [swift, verb, "--package-path", str(ROOT), "--scratch-path", str(scratch / "build")],
                    cwd=scratch, env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0,
                                 f"swift {verb} failed:\n{result.stdout[-6000:]}\n{result.stderr[-6000:]}")


if __name__ == "__main__":
    unittest.main()
