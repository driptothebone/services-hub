"""Throwaway preferences suites go through one helper (#42).

Mac test runs left about 280 `UserDefaults(suiteName:)` suites behind as
real files in ~/Library/Preferences (`ServicesHubThemeSettingsTests`,
`ServicesHubCurationTests`). Every test now makes them through
`ThrowawayDefaults` (Tests/ThrowawayDefaults.swift). On macOS it names every
suite by an absolute path in its own temporary folder, so cfprefsd never keeps
one in ~/Library/Preferences, and `remove` deletes only that file.

This guard fails on any other way to make a suite: a raw
`UserDefaults(suiteName:)`, a hand-made suite name, or a `UserDefaults`
subclass built with a suite outside the helper's own closure. In-memory
subclasses (`MemoryDefaults`, `ShotDefaults`: no suite in their class chain,
built with no arguments) stay allowed. It reads whole Swift expressions, not
lines: comments and string contents are blanked first, then every call is
read with its whole argument list, across newlines.

It also checks the macOS name builder (the helper's folder), that no test
builds a suite's file path by hand, that test-cooperative.sh compiles the
helper wherever a test uses it, and that the shipped app, widget, CLI and
Linux package never see the helper. Reads sources only; runs the same on
macOS and Linux.
"""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HELPER = "Tests/ThrowawayDefaults.swift"
SCANNED = [ROOT / "Sources", ROOT / "Tests", ROOT / "tools"]

IDENTIFIER = re.compile(r"[A-Za-z_]\w*")
CLASS = re.compile(r"\bclass\s+([A-Za-z_]\w*)\s*:\s*([A-Za-z_][\w.]*)")
CALLEE = re.compile(r"((?:\.\s*)?[A-Za-z_][\w]*(?:\s*\.\s*[A-Za-z_]\w*)*)\s*[?!]?\s*$")
HELPER_CALL = re.compile(r"\bThrowawayDefaults\s*\.\s*(?:make|open)\s*(?:<[^>]*>)?\s*\(")
STRING_START = re.compile(r'(#*)("""|")')
ARGUMENT = re.compile(r"\s*([A-Za-z_]\w*)\s*:(?!:)\s*(.*)$", re.S)
SUITE_LABELS = ("suiteName", "suite")
DECLARATION_KEYWORDS = ("func", "case", "subscript")


def code_only(text: str) -> str:
    """`text` with every comment and the contents of every string literal
    replaced by spaces (newlines kept, so offsets and line numbers stay).
    String delimiters stay, and so does the code inside `\\( )`
    interpolations (its `\\(` and `)` are blanked, so parentheses balance)."""
    out = list(text)
    n = len(text)
    i = 0
    # Modes: ["code", paren depth] (the file, or an interpolation) and
    # ["string", hashes, multiline].
    stack = [["code", 0]]

    def blank(a: int, b: int) -> None:
        for k in range(a, min(b, n)):
            if out[k] != "\n":
                out[k] = " "

    while i < n:
        mode = stack[-1]
        c = text[i]
        if mode[0] == "code":
            if c == "/" and text.startswith("//", i):
                end = text.find("\n", i)
                end = n if end < 0 else end
                blank(i, end)
                i = end
                continue
            if c == "/" and text.startswith("/*", i):
                depth, j = 1, i + 2
                while j < n and depth:
                    if text.startswith("/*", j):
                        depth, j = depth + 1, j + 2
                    elif text.startswith("*/", j):
                        depth, j = depth - 1, j + 2
                    else:
                        j += 1
                blank(i, j)
                i = j
                continue
            if c in '#"':
                start = STRING_START.match(text, i)
                if start:
                    stack.append(["string", len(start.group(1)), start.group(2) == '"""'])
                    i = start.end()
                    continue
            if c == "(":
                mode[1] += 1
            elif c == ")":
                if mode[1] == 0 and len(stack) > 1:
                    stack.pop()  # the end of an interpolation: back in its string
                    out[i] = " "
                    i += 1
                    continue
                mode[1] = max(0, mode[1] - 1)
            i += 1
            continue
        # In a string literal.
        _, hashes, multiline = mode
        close = ('"""' if multiline else '"') + "#" * hashes
        if text.startswith(close, i):
            stack.pop()
            i += len(close)
            continue
        escape = "\\" + "#" * hashes
        if c == "\\" and text.startswith(escape, i):
            after = i + len(escape)
            if after < n and text[after] == "(":
                blank(i, after + 1)
                stack.append(["code", 0])
                i = after + 1
                continue
            blank(i, after + 1)
            i = after + 1
            continue
        if c == "\n" and not multiline:
            stack.pop()  # an unterminated literal: never swallow the file
            i += 1
            continue
        if c != "\n":
            out[i] = " "
        i += 1
    return "".join(out)


def pairs(code: str, opening: str, closing: str) -> dict:
    """Each `opening` offset in `code` mapped to its matching `closing`."""
    found, stack = {}, []
    for index, char in enumerate(code):
        if char == opening:
            stack.append(index)
        elif char == closing and stack:
            found[stack.pop()] = index
    return found


def top_level_arguments(code: str, start: int, end: int) -> list:
    """The arguments between `(` at `start` and `)` at `end`: (label, value)."""
    found, depth, piece = [], 0, start + 1
    for index in range(start + 1, end + 1):
        char = code[index] if index < end else ","
        if char in "([{":
            depth += 1
        elif char in ")]}":
            depth -= 1
        elif char == "," and depth == 0:
            text = code[piece:index]
            match = ARGUMENT.match(text)
            found.append((match.group(1), match.group(2).strip()) if match else (None, text.strip()))
            piece = index + 1
    return found


def declared_classes(code: str) -> list:
    """(name, superclass's last name component, body) for every class."""
    braces = pairs(code, "{", "}")
    found = []
    for match in CLASS.finditer(code):
        opening = code.find("{", match.end())
        body = code[opening:braces.get(opening, opening) + 1] if opening >= 0 else ""
        found.append((match.group(1), match.group(2).split(".")[-1], body))
    return found


def subclasses_of_user_defaults(declared: list) -> set:
    """`UserDefaults` subclasses, at any depth, with a suite of their own (not
    the standard search list, `super.init(suiteName: nil)`)."""
    names = {"UserDefaults"}
    grew = True
    while grew:
        grew = False
        for name, base, _ in declared:
            if base in names and name not in names:
                names.add(name)
                grew = True
    standard = {name for name, _, body in declared
                if re.search(r"super\s*\.\s*init\s*\(\s*suiteName\s*:\s*nil\s*\)", body)}
    return names - {"UserDefaults"} - standard


def subclasses_in(text: str) -> set:
    return subclasses_of_user_defaults(declared_classes(code_only(text)))


def helper_closures(code: str, parens: dict) -> set:
    """The `{` offsets of closures handed to `ThrowawayDefaults.make/open`:
    the trailing one, or one among the call's arguments."""
    found = set()
    for match in HELPER_CALL.finditer(code):
        opening = match.end() - 1
        closing = parens.get(opening)
        if closing is None:
            continue
        depth = 0
        for index in range(opening + 1, closing):
            char = code[index]
            if char == "{" and depth == 0:
                found.add(index)
            if char in "([{":
                depth += 1
            elif char in ")]}":
                depth -= 1
        after = re.match(r"\s*\{", code[closing + 1:closing + 200])
        if after:
            found.add(closing + after.end())
    return found


def closure_names(code: str, opening: int) -> set:
    """What a helper closure calls the suite name it is handed."""
    names = {"$0"}
    head = re.match(r"\{\s*(?:\(\s*)?([A-Za-z_]\w*)\s*(?:\)\s*)?(?:->\s*[\w.?!]+\s*)?in\b", code[opening:opening + 200])
    if head and head.group(1) != "_":
        names.add(head.group(1))
    return names


def chain_bodies(declared: list) -> dict:
    """Each declared class name mapped to every (base, body) it is declared with."""
    found = {}
    for name, base, body in declared:
        found.setdefault(name, []).append((base, body))
    return found


def memory_only_classes(declared: list) -> set:
    """`UserDefaults` subclasses with no suite anywhere in their class chain
    (no `suiteName` in any declaration of them or their bases): built with
    no arguments they are the standard search list, kept in memory by their
    own overrides, never a suite."""
    chains = chain_bodies(declared)

    def memory_only(name: str, seen: frozenset) -> bool:
        if name == "UserDefaults":
            return True
        if name in seen or name not in chains:
            return False
        return all("suiteName" not in body and memory_only(base, seen | {name}) for base, body in chains[name])

    return {name for name in subclasses_of_user_defaults(declared) if memory_only(name, frozenset())}


def problems(path: str, text: str, subclasses: set = frozenset(), memory_only: set = frozenset()) -> list:
    """Every way `text` makes a preferences suite other than the helper.
    `subclasses`: `UserDefaults` subclasses declared anywhere; `memory_only`:
    those of them with no suite in their chain."""
    if path == HELPER:
        return []
    code = code_only(text)
    local = declared_classes(code)
    classes = {"UserDefaults"} | set(subclasses) | subclasses_of_user_defaults(local)
    in_memory = (set(memory_only) | memory_only_classes(local)) - (
        {name for name, _, body in local if "suiteName" in body})
    parens = pairs(code, "(", ")")
    braces = pairs(code, "{", "}")
    closures = helper_closures(code, parens)
    found = []

    def where(offset: int) -> str:
        return f"{path}:{code.count(chr(10), 0, offset) + 1}"

    def innermost_brace(offset: int):
        best = None
        for opening, closing in braces.items():
            if opening < offset < closing and (best is None or opening > best):
                best = opening
        return best

    def from_helper(offset: int, values: list) -> bool:
        """Inside a helper closure (that one itself, not a closure nested in
        it) and built from the name the helper hands it."""
        brace = innermost_brace(offset)
        if brace is None or brace not in closures:
            return False
        names = closure_names(code, brace)
        return any(token in names for value in values for token in re.findall(r"\$\d+|[A-Za-z_]\w*", value))

    for opening, closing in parens.items():
        window = code[max(0, opening - 200):opening]
        arguments_text = code[opening:closing]
        if "suite" not in arguments_text and not any(name in window[-120:] for name in classes):
            continue  # cannot make a suite: no suite argument, no suite type
        callee_match = CALLEE.search(window)
        if not callee_match:
            continue
        callee = re.sub(r"\s+", "", callee_match.group(1))
        keyword = re.search(r"([A-Za-z_]\w*)\s*$", window[:callee_match.start()])
        if keyword and keyword.group(1) in DECLARATION_KEYWORDS:
            continue  # `func f(suiteName:)`, `case x(suite:)`: a declaration
        parts = callee.lstrip(".").split(".")
        if parts == ["init"] and not callee.startswith("."):
            continue  # an initializer's own declaration
        arguments = top_level_arguments(code, opening, closing)
        labels = {label: value for label, value in arguments if label}
        values = [value for _, value in arguments if value]
        built = parts[-2] if len(parts) >= 2 and parts[-1] == "init" else parts[-1]
        if built in classes:
            if built == "UserDefaults" and not any(label in labels for label in SUITE_LABELS):
                continue  # not a suite
            if built in in_memory and not values:
                continue  # an in-memory subclass with no suite: `MemoryDefaults()`
            if not from_helper(opening, values):
                kind = ("raw UserDefaults(suiteName:); use ThrowawayDefaults.make" if built == "UserDefaults"
                        else f"{built} built outside ThrowawayDefaults.make/open")
                found.append(f"{where(opening)}: {kind}")
            continue
        if len(parts) == 2 and parts[0] in ("super", "self") and parts[1] == "init":
            value = labels.get("suiteName")
            if value is not None and value != "nil" and not IDENTIFIER.fullmatch(value):
                found.append(f"{where(opening)}: suite name {value!r} not from ThrowawayDefaults")
            continue  # a subclass's init forwarding the name it was given
        implicit = callee.startswith(".") and parts == ["init"]
        for label in (SUITE_LABELS if implicit else ("suiteName",)):
            value = labels.get(label)
            if value is None or value == "nil" or from_helper(opening, [value]):
                continue
            found.append(f"{where(opening)}: suite name {value!r} not from ThrowawayDefaults")
    return sorted(set(found), key=lambda line: (int(line.split(":")[1]), line))


def swift_files():
    for folder in SCANNED:
        for path in sorted(folder.rglob("*.swift")):
            if ".build" in path.parts:
                continue
            yield path.relative_to(ROOT).as_posix(), path.read_text(encoding="utf-8")


def all_declared(files) -> list:
    return [entry for _, text in files for entry in declared_classes(code_only(text))]


PROBE = "Tests/Probe.swift"
OWN_TESTS = "Tests/ThrowawayDefaultsTests.swift"
# The only lines outside the helper that name Library/Preferences: the
# helper's own tests, watching it and asserting a file is not there.
OWN_TEST_PREFERENCES = {'return try realHome() + "/Library/Preferences"',
                        'expect(!path.contains("/Library/Preferences/"), "never in Library/Preferences: \\(path)")'}
# A suite's file built by hand: `\(suite).plist`, `suite + ".plist"`.
SUITE_PLIST = re.compile(r"\\\(\s*(?:self\.)?\w*[Ss]uite\w*\s*\)\.plist|\b\w*[Ss]uite\w*\s*\+\s*\"\.plist\"")
# The suites #42 found left behind on the Mac: (file, label, uses).
FORMER_SUITES = (
    ("Tests/CurationTests.swift", "ServicesHubCurationTests.endpoint", 1),
    ("Tests/CurationTests.swift", "ServicesHubCurationTests.ipv6", 1),
    ("Tests/CurationTests.swift", "ServicesHubCurationTests", 1),
    ("Tests/ThemeSettingsTests.swift", "ServicesHubThemeSettingsTests", 1),
)


def uncommented_lines(text: str) -> str:
    """`text` without its `//` comment lines (string literals kept)."""
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("//"))


def compile_blocks(script: str) -> list:
    """Each `xcrun swiftc` command of a shell script, continuation lines joined."""
    joined = re.sub(r"\\\n", " ", script)
    return [line for line in joined.splitlines() if line.lstrip().startswith("xcrun swiftc")]


class ThrowawayDefaultsGuardTests(unittest.TestCase):
    def test_no_suite_is_made_outside_the_helper(self) -> None:
        files = list(swift_files())
        declared = all_declared(files)
        subclasses = subclasses_of_user_defaults(declared)
        memory = memory_only_classes(declared)
        self.assertTrue({"Suite", "MemoryDefaults", "ShotDefaults"} <= subclasses, subclasses)
        self.assertEqual(memory, {"MemoryDefaults", "ShotDefaults"}, "the in-memory subclasses")
        found = [problem for path, text in files for problem in problems(path, text, subclasses, memory)]
        self.assertEqual(found, [], "\n".join(found))

    def test_every_helper_suite_drops_writes_after_remove(self) -> None:
        # `make`/`open` take only `ThrowawayDefaults.Suite` and its subclasses,
        # which drop every write once the suite is removed.
        declared = all_declared(swift_files())
        own = subclasses_of_user_defaults(declared) - memory_only_classes(declared)
        direct = sorted(name for name, base, _ in declared if base == "UserDefaults" and name in own)
        self.assertEqual(direct, ["Suite"], "a UserDefaults subclass with a suite not built on ThrowawayDefaults.Suite")
        helper = re.sub(r"\s+", " ", code_only((ROOT / HELPER).read_text(encoding="utf-8")))
        for needle in ("make<Defaults: Suite>", "open<Defaults: Suite>", "class Suite: UserDefaults"):
            self.assertIn(needle, helper, needle)

    def test_the_helper_removes_only_the_file_on_macos(self) -> None:
        text = (ROOT / HELPER).read_text(encoding="utf-8")
        code = code_only(text)
        self.assertIn("XDG_CONFIG_HOME", text)
        for needle in ("removeRegularFile(suiteFile(suite).path)", "made.remove(suite)", "removed.insert(suite)"):
            self.assertIn(needle, code, needle)
        uncommented = uncommented_lines(text)
        self.assertNotIn("CFFIXED_USER_HOME", uncommented, "cfprefsd ignores it")
        remove = code[code.index("static func remove("):code.index("static var unremoved")]
        # Every preferences call in `remove` is in its Linux-only branch; the
        # macOS branch only refuses names outside the helper's folder.
        branches = re.search(r"#if !canImport\(Darwin\)(.*?)#else(.*?)#endif", remove, re.S)
        self.assertIsNotNone(branches)
        linux, darwin_branch = branches.group(1), branches.group(2)
        self.assertIn("removePersistentDomain(forName: suite)", linux)
        self.assertIn("guard isInFolder(suite) else { return }", re.sub(r"\s+", " ", darwin_branch))
        darwin = remove.replace(branches.group(0), "") + darwin_branch
        for call in ("removePersistentDomain", "synchronize", "removeObject", "CFPreferences", "UserDefaults(",
                     "Suite(", "removeSuite"):
            self.assertNotIn(call, darwin, f"{call} reaches cfprefsd on macOS")

    def test_macos_suite_names_are_absolute_paths_in_the_helpers_folder(self) -> None:
        # A suite named by an absolute path keeps its plist there, never in
        # ~/Library/Preferences (where deleting it raced cfprefsd).
        text = (ROOT / HELPER).read_text(encoding="utf-8")
        uncommented = uncommented_lines(text)
        self.assertIn('static let folderName = "ServicesHub-ThrowawayDefaults"', uncommented)
        self.assertRegex(uncommented, r"folder = try ownFolder\(in: FileManager\.default\.temporaryDirectory\.path\)")
        self.assertIn("realpath(base, nil)", uncommented)
        self.assertIn("mkdir(folder, 0o700)", uncommented)
        for refusal in ("is a link", "is not a folder", "is not this user's", "is open to others"):
            self.assertIn(refusal, uncommented, refusal)
        self.assertIn("_ = prune(folder, now: Date())", uncommented)
        self.assertIn("static let pruneAge: TimeInterval = 60 * 60", uncommented)
        self.assertNotIn("Library/Preferences", uncommented, "the helper never names ~/Library/Preferences")
        self.assertNotIn("getpwuid", uncommented, "the helper needs no home folder")
        start = uncommented.index("static func newSuite(")
        builder = uncommented[start:uncommented.index("\n    }\n", start)]
        branches = re.search(r"#if canImport\(Darwin\)(.*?)#else(.*?)#endif", builder, re.S)
        self.assertIsNotNone(branches, builder)
        darwin = [line.strip() for line in branches.group(1).strip().splitlines()]
        self.assertEqual(darwin, ['let suite = "\\(folder)/\\(name)"'], "macOS names must be <folder>/<label>.<UUID>")
        self.assertEqual(branches.group(2).strip(), "let suite = name", "Linux names stay <label>.<UUID>")
        self.assertIn('let name = "\\(label).\\(UUID().uuidString)"', builder)
        self.assertIn("precondition(isLabel(label)", builder)
        file = uncommented[uncommented.index("static func suiteFile("):]
        darwin_match = re.search(r"#if canImport\(Darwin\)(.*?)#else", file, re.S)
        assert darwin_match is not None, file
        darwin_file = darwin_match.group(1)
        self.assertIn('return URL(fileURLWithPath: "\\(suite).plist")', darwin_file)
        self.assertIn("precondition(isInFolder(suite)", darwin_file)

    def test_no_test_builds_a_preferences_path_from_a_suite_name(self) -> None:
        # The helper's `suiteFile` is the only map from a suite to its file,
        # and only the helper removes a suite. The one `Library/Preferences`
        # outside it is the leftover watch in ThrowawayDefaultsTests.
        found = []
        for path, text in swift_files():
            if path == HELPER:
                continue
            code = code_only(text)
            for number, line in enumerate(text.splitlines(), 1):
                if line.lstrip().startswith("//"):
                    continue
                if "Library/Preferences" in line and not (path == OWN_TESTS and line.strip() in OWN_TEST_PREFERENCES):
                    found.append(f"{path}:{number}: hard-coded Library/Preferences")
                if path != OWN_TESTS and SUITE_PLIST.search(line):
                    found.append(f"{path}:{number}: a suite's file built by hand; use ThrowawayDefaults.suiteFile")
            if path != OWN_TESTS:
                for match in re.finditer(r"\b(removePersistentDomain|removeSuite)\b", code):
                    found.append(f"{path}:{code.count(chr(10), 0, match.start()) + 1}: {match.group(1)}; "
                                 "use ThrowawayDefaults.remove")
        self.assertEqual(found, [], "\n".join(found))
        for line in ('let p = home + "/Library/Preferences/\\(suite).plist"', 'let p = "\\(suiteName).plist"',
                     'let p = dir + "/" + suite + ".plist"'):
            self.assertTrue("Library/Preferences" in line or SUITE_PLIST.search(line), line)

    def test_every_former_suite_now_uses_the_helper(self) -> None:
        # Keep the old labels, so a leftover still says which test made it.
        for path, label, uses in FORMER_SUITES:
            text = (ROOT / path).read_text(encoding="utf-8")
            call = f'let (defaults, suite) = ThrowawayDefaults.make("{label}")'
            self.assertEqual(text.count(call), uses, f"{path}: {call}")
            self.assertNotIn(f'"{label}.\\(UUID().uuidString)"', text, f"{path}: a hand-made {label} name")
        for path in {path for path, _, _ in FORMER_SUITES}:
            text = (ROOT / path).read_text(encoding="utf-8")
            self.assertEqual(text.count("ThrowawayDefaults.make("), text.count("defer { ThrowawayDefaults.remove(suite) }"),
                             f"{path}: every suite it makes is removed")

    def test_test_cooperative_compiles_the_helper_wherever_a_test_uses_it(self) -> None:
        script = (ROOT / "scripts" / "test-cooperative.sh").read_text(encoding="utf-8")
        blocks = compile_blocks(script)
        users = {path for path, text in swift_files()
                 if path.startswith("Tests/") and path != HELPER and "ThrowawayDefaults." in code_only(text)}
        self.assertEqual(users, {"Tests/CurationTests.swift", "Tests/ThemeSettingsTests.swift", OWN_TESTS})
        for user in users:
            lines = [block for block in blocks if re.search(rf"(?<![\w/]){re.escape(user)}\b", block)]
            self.assertTrue(lines, f"{user} is not compiled by test-cooperative.sh")
            for block in lines:
                self.assertIn(HELPER, block.split(), f"{user} is compiled without {HELPER}")
        own = [block for block in blocks if OWN_TESTS in block.split()]
        self.assertEqual(len(own), 1, "ThrowawayDefaultsTests is compiled once")
        output = re.search(r'-o "(\$SCRATCH/[\w-]+)"', own[0])
        assert output is not None, own[0]
        self.assertIn(f'\n"{output.group(1)}"\n', script, "test-cooperative.sh runs ThrowawayDefaultsTests")

    def test_the_shipped_app_never_sees_the_helper(self) -> None:
        # Test-only: not in the app, widget, CLI or helper targets, not in the
        # Linux package, and no shipped source calls it.
        project = (ROOT / "Services Hub.xcodeproj" / "project.pbxproj").read_text(encoding="utf-8")
        self.assertNotIn("ThrowawayDefaults", project)
        package = (ROOT / "Package.swift").read_text(encoding="utf-8")
        self.assertNotIn("ThrowawayDefaults", package)
        self.assertIn('path: "Tests/Linux"', package, "the Linux test target never sees Tests/ThrowawayDefaults.swift")
        for path in sorted((ROOT / "Sources").rglob("*.swift")) + sorted((ROOT / "tools").rglob("*.swift")):
            self.assertNotIn("ThrowawayDefaults", path.read_text(encoding="utf-8"), path.relative_to(ROOT).as_posix())
        for script in ("build.sh", "make-dmg.sh", "notarize.sh"):
            self.assertNotIn("ThrowawayDefaults", (ROOT / script).read_text(encoding="utf-8"), script)

    def assertCaught(self, text: str, name: str, subclasses: set = frozenset(), memory: set = frozenset()) -> None:
        self.assertNotEqual(problems(PROBE, text, subclasses, memory), [], name)

    def assertAllowed(self, text: str, name: str, subclasses: set = frozenset(), memory: set = frozenset()) -> None:
        self.assertEqual(problems(PROBE, text, subclasses, memory), [], name)

    def test_the_guard_catches_every_other_way(self) -> None:
        bad = {
            "raw": 'let d = UserDefaults(suiteName: "x")!',
            "raw init": "let d = UserDefaults.init(suiteName: name)",
            "spaced": "let d = UserDefaults( suiteName : name)",
            "the old CurationTests line": ('let suite = "ServicesHubCurationTests.\\(UUID().uuidString)"\n'
                                           "let defaults = UserDefaults(suiteName: suite)!"),
            "literal to a subclass": 'let d = Probe(suiteName: "ServicesHub.X.\\(UUID())")',
            "hand-made super name": 'override init() { super.init(suiteName: "x.\\(UUID().uuidString)")! }',
            "subclass outside the helper": "final class Probe: UserDefaults {}\nlet p = Probe(suiteName: name)",
            "custom init outside": "final class Probe: UserDefaults { init(s: String) { super.init(suiteName: s)! } }\nlet p = Probe(s: n)",
            "a suite-forwarding init() built bare": ("final class Probe: UserDefaults { init() { super.init(suiteName: Probe.n)! } }\n"
                                                    "let p = Probe()"),
            "multiline raw": "let d = UserDefaults(\n    suiteName:\n        name\n)!",
            "raw in a closure over lines": "let all = names.map { UserDefaults(\n suiteName: $0\n)! }",
            "subclass .init(suiteName:)": "let r = OtherDefaults.init(suiteName: name)",
            "implicit member init": "let d: UserDefaults = .init(suiteName: name)!",
            "an initializer reference": "let make = UserDefaults.init(suiteName:)",
            "raw inside an interpolation": 'print("\\(UserDefaults(suiteName: name)!)")',
            "a nested closure's $0, not the helper's": (
                'let x = ThrowawayDefaults.make("X") { _ in names.map { UserDefaults(suiteName: $0) }.first! }'),
            "a literal inside the helper closure": 'let x = ThrowawayDefaults.make("X") { _ in UserDefaults(suiteName: "fixed") }',
            "a subclass of a subclass": ("final class Probe: UserDefaults {}\nfinal class Deeper: Probe {}\n"
                                         "let d = Deeper(suiteName: name)"),
            "a subclass of the helper's Suite": "final class Probe: ThrowawayDefaults.Suite {}\nlet p = Probe(suiteName: n)",
            "the helper's Suite itself": "let d = ThrowawayDefaults.Suite(suiteName: name)",
            "an in-memory subclass given a suite": "let d = MemoryDefaults(suiteName: name)",
        }
        for name, text in bad.items():
            self.assertCaught(text, name, {"OtherDefaults", "Suite", "MemoryDefaults"}, {"MemoryDefaults"})
        # A subclass declared in another file is still caught, on one line or several.
        self.assertCaught("let r = OtherDefaults(suiteName: s)", "declared elsewhere", {"OtherDefaults"})
        self.assertCaught("let r = OtherDefaults(\n    suiteName: s\n)", "declared elsewhere, multiline", {"OtherDefaults"})
        # Bare construction is allowed only for an in-memory subclass.
        self.assertCaught("let r = OtherDefaults()", "a bare subclass with a suite in its chain", {"OtherDefaults"})

    def test_the_guard_allows_the_helper_and_ordinary_code(self) -> None:
        good = {
            "helper": 'let (d, s) = ThrowawayDefaults.make("ServicesHub.X")',
            "subclass via helper": ("final class Probe: UserDefaults { init(s: String) { super.init(suiteName: s)! } }\n"
                                    'let p = ThrowawayDefaults.make("X") { Probe(s: $0) }'),
            "inherited init via helper": ("final class Probe: UserDefaults {}\n"
                                          'let p = ThrowawayDefaults.make("X") { Probe(suiteName: $0) }'),
            "multiline helper closure": 'let x = ThrowawayDefaults.make("X") {\n    UserDefaults(suiteName: $0)\n}',
            "multiline helper call and closure": ('let x = ThrowawayDefaults.make(\n    "X"\n) {\n'
                                                  "    UserDefaults(\n        suiteName: $0\n    )\n}"),
            "named closure parameter": 'let x = ThrowawayDefaults.make("X") { name in OtherDefaults(suiteName: name) }',
            "closure among the arguments": "let d = ThrowawayDefaults.open(suite, { OtherDefaults(suiteName: $0) })",
            "standard search list": "final class Probe: UserDefaults { init() { super.init(suiteName: nil)! } }\nlet p = Probe()",
            "an in-memory subclass declared here": ("private final class MemoryDefaults: UserDefaults {\n"
                                                    "    private var values: [String: Any] = [:]\n"
                                                    "    override func set(_ value: Any?, forKey key: String) { values[key] = value }\n"
                                                    "}\nstatic func withSuite(_ body: (UserDefaults) -> Void) { body(MemoryDefaults()) }"),
            "an in-memory subclass declared elsewhere": "let defaults = ShotDefaults()",
            "reading a domain": "let saved = defaults.persistentDomain(forName: suiteName)",
            "a doc comment": "/// never `UserDefaults(suiteName:)` by hand",
            "a block comment over lines": "/* never\n   UserDefaults(suiteName: name)\n */",
            "a string": 'let message = "UserDefaults(suiteName: x) is refused"',
            "a multiline string": 'let message = """\n    UserDefaults(\n      suiteName: x)\n    """',
            "a raw string": 'let message = #"UserDefaults(suiteName: "x")"#',
            "declarations": "func open(suiteName: String) -> Bool { true }\ninit(suite: String) { }",
            "the standard defaults": "let d = UserDefaults.standard\nlet n = UserDefaults.didChangeNotification",
        }
        for name, text in good.items():
            self.assertAllowed(text, name, {"OtherDefaults", "ShotDefaults"}, {"ShotDefaults"})
        self.assertEqual(problems(HELPER, "let d = UserDefaults(suiteName: suite)"), [])

    def test_memory_only_classes_need_no_suite_in_their_chain(self) -> None:
        declared = declared_classes(code_only(
            "final class Plain: UserDefaults { var v = 1 }\n"
            "final class Deeper: Plain {}\n"
            "class Forwarding: UserDefaults { init(n: String) { super.init(suiteName: n)! } }\n"
            "final class Below: Forwarding {}\n"
            "final class OnSuite: ThrowawayDefaults.Suite {}\n"))
        self.assertEqual(memory_only_classes(declared), {"Plain", "Deeper"})

    def test_the_problem_names_the_line_the_call_starts_on(self) -> None:
        found = problems(PROBE, "let a = 1\n/* x\n y */\nlet d = UserDefaults(\n    suiteName:\n        name\n)!")
        self.assertEqual(found, [f"{PROBE}:4: raw UserDefaults(suiteName:); use ThrowawayDefaults.make"])

    def test_comments_and_strings_are_blanked_but_offsets_stay(self) -> None:
        text = 'a // c\nb = "s\\"t\\(x(1))u" /* d /* e */ f */ g\n#"r"#'
        code = code_only(text)
        self.assertEqual(len(code), len(text))
        self.assertEqual(code.count("\n"), text.count("\n"))
        self.assertNotIn("c", code.split("\n")[0])
        self.assertIn("x(1)", code)
        self.assertEqual(code.count("("), code.count(")"), code)
        for gone in "studer":
            self.assertNotIn(gone, code.replace("x(1)", ""), gone)
        self.assertIn("g", code)


if __name__ == "__main__":
    unittest.main()
