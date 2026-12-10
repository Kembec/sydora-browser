#!/usr/bin/env python3
"""Static half of the privacy regression gate (RF-007).

Checks the invariants of sydora/docs/PRIVACY-CONSTITUTION.md that can be
read from the source, without a browser. The allowlists live in
sydora/security/egress.json ("code"), each entry with its purpose, so an
exception is visible in review and never silent.

  privacy_check.py [--root DIR]     exit 1 and one line per violation
  privacy_check.py --self-test      the checks against broken fixtures
"""
import argparse
import json
import os
import re
import shutil
import sys
import tempfile

SWIFT = "App/Sources"
ENGINE = "engine/chromium/sydora"
GOOGLE_HOSTS = re.compile(
    r"(?<![\w.-])((?:[\w-]+\.)*(?:google\.com|googleapis\.com|gstatic\.com|googleusercontent\.com|"
    r"gvt1\.com|gvt2\.com|doubleclick\.net|google-analytics\.com|googletagmanager\.com|youtube\.com))")


def sources(root, folder, suffixes):
    base = os.path.join(root, folder)
    for directory, _, files in os.walk(base):
        for name in sorted(files):
            if name.endswith(suffixes):
                path = os.path.join(directory, name)
                yield os.path.relpath(path, root), open(path, encoding="utf-8", errors="replace").read()


def code_lines(text):
    """Lines without // comments (so documentation may name what code may not do)."""
    for number, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if stripped.startswith("//") or stripped.startswith("///") or stripped.startswith("*"):
            continue
        yield number, line.split(" // ")[0]


def flat(text):
    """Code without comments, with chained calls split over lines joined
    (`ChromiumFetch\n    .authenticated(` reads as one call), and the line
    each position came from."""
    kept = []
    for number, line in code_lines(text):
        kept.append((number, line))
    joined, lines = "", []
    for number, line in kept:
        piece = line.strip()
        if joined and (piece.startswith(".") or joined.endswith(".")):
            joined += piece
            lines.extend([number] * len(piece))
        else:
            if joined:
                joined += "\n"
                lines.append(number)
            joined += piece
            lines.extend([number] * len(piece))
    return joined, lines


def matches(text, pattern):
    """(line, match) for every match of pattern in the flattened code."""
    joined, lines = flat(text)
    for match in re.finditer(pattern, joined):
        yield (lines[match.start()] if lines else 0), match.group(0)


def check(root):
    with open(os.path.join(root, "sydora/security/egress.json"), encoding="utf-8") as handle:
        code = json.load(handle).get("code", {})
    problems = []
    swift = dict(sources(root, SWIFT, (".swift",)))
    engine = dict(sources(root, ENGINE, (".mm", ".cc", ".h")))

    # PRIV-SEARCH-1: no remote suggestions, no imposed engine, by default.
    library = swift.get("App/Sources/Sydora/Model/Library.swift", "")
    if not re.search(r"^\s*var searchSuggestions = false\b", library, re.M):
        problems.append("PRIV-SEARCH-1 Library.swift: remote search suggestions must default to off")
    if re.search(r"^\s*var searchEngine = SearchEngine\.google\b", library, re.M):
        problems.append("PRIV-SEARCH-1 Library.swift: Google must not be the imposed default search engine")

    # PRIV-NET-1: every fetch names its identity; nothing reaches Chromium's
    # credentialed fetch except the registered callers.
    fetch_callers = set(code.get("fetch_callers", {}))
    public_callers = set(code.get("public_fetch_callers", {}))
    authenticated = set(code.get("authenticated_callers", {}))
    door = "App/Sources/Sydora/Model/ChromiumFetch.swift"
    for path, text in swift.items():
        for number, found in matches(text, r"\bfetchURL\b|\bfetchSiteURL\b|\bfetchPublicURL\b"):
            if path not in fetch_callers:
                problems.append(f"PRIV-NET-1 {path}:{number}: raw Chromium fetch outside ChromiumFetch "
                                "(register it in egress.json code.fetch_callers with its purpose)")
        if path == door:
            continue
        for number, found in matches(text, r"\bChromiumFetch\s*\.\s*(\w+)"):
            member = found.split(".")[-1].strip()
            if member == "authenticated" and path not in authenticated:
                problems.append(f"PRIV-NET-1 {path}:{number}: credentialed fetch from an unregistered caller "
                                "(egress.json code.authenticated_callers)")
            elif member == "publicResource" and path not in public_callers:
                problems.append(f"PRIV-NET-1 {path}:{number}: public fetch from an unregistered caller "
                                "(egress.json code.public_fetch_callers)")
            elif member not in ("authenticated", "publicResource"):
                problems.append(f"PRIV-NET-1 {path}:{number}: ChromiumFetch.{member} is not a fetch door; "
                                "use publicResource or authenticated(as:) (no aliases)")
        # Live Folders' fetch is injectable and carries a profile's cookies.
        for number, found in matches(text, r"\buseFetch\b"):
            if path not in authenticated and not path.endswith("/LiveFolders.swift"):
                problems.append(f"PRIV-NET-1 {path}:{number}: Live Folders fetch replaced from an unregistered "
                                "place (egress.json code.authenticated_callers)")
    fetch = swift.get("App/Sources/Sydora/Model/ChromiumFetch.swift", "")
    if re.search(r"OACProfile\s*=\s*\.default", fetch):
        problems.append("PRIV-NET-1 ChromiumFetch.swift: no default profile; the caller names the identity")

    # PRIV-ID-1: Google account detection only as an explicit user action;
    # no account pictures, nothing kept.
    for path, text in swift.items():
        for number, line in code_lines(text):
            if re.search(r"ListAccounts\?", line) and path not in code.get("account_detection", {}):
                problems.append(f"PRIV-ID-1 {path}:{number}: Google account lookup outside the registered module")
            if re.search(r"\bphotoURL\b|googleusercontent", line):
                problems.append(f"PRIV-ID-1 {path}:{number}: no Google account pictures are fetched or kept")
    triggers = set(code.get("account_detection_triggers", {})) | set(code.get("account_detection", {}))
    for path, text in swift.items():
        if path in triggers:
            continue
        pattern = r"(?<!func )\bcheckAccounts\s*\("
        if re.search(r"\bGoogleAccounts\b", text):
            pattern += r"|\.check\s*\("   # also through an alias of GoogleAccounts.shared
        for number, found in matches(text, pattern):
            problems.append(f"PRIV-ID-1 {path}:{number}: account check triggered from an unregistered place "
                            "(it must be a button the user presses; egress.json code.account_detection_triggers)")
    accounts = swift.get("App/Sources/Sydora/Model/GoogleAccounts.swift", "")
    if re.search(r"UserDefaults|FileManager|\.write\(to:", accounts):
        problems.append("PRIV-ID-1 GoogleAccounts.swift: account answers stay in memory only")

    # PRIV-HOST-1: in code that can make requests by itself (it calls
    # ChromiumFetch or Chromium's fetch), every Google-family host is
    # registered with a purpose. Hosts used only to recognise pages (badges,
    # titles, picture-in-picture) send nothing and are not listed.
    allowed = code.get("google_hosts", {})
    egress = re.compile(r"\bChromiumFetch\b|\bfetchURL\b|\bfetchSiteURL\b|\bfetchPublicURL\b|SimpleURLLoader|\bURLSession\b|\buseFetch\b")
    for path, text in {**swift, **engine}.items():
        if "/SelfTest" in path or not egress.search(text):
            continue
        for number, line in code_lines(text):
            for host in GOOGLE_HOSTS.findall(line):
                if host.lower() not in allowed.get(path, []):
                    problems.append(f"PRIV-HOST-1 {path}:{number}: {host} is not registered for this file "
                                    "(egress.json code.google_hosts)")

    # PRIV-TEL-1: Sydora never turns on Chromium reporting or remote config.
    forbidden = code.get("forbidden_switches", [])
    for path, text in {**swift, **engine}.items():
        for number, line in code_lines(text):
            for token in forbidden:
                if token in line:
                    problems.append(f"PRIV-TEL-1 {path}:{number}: {token} is forbidden")

    # PRIV-CHR-1: Chromium's background services stay off: every preference
    # the registry lists is applied by ChromiumPrivacy.
    privacy = "\n".join(line for _, line in code_lines(swift.get("App/Sources/Sydora/Model/ChromiumPrivacy.swift", "")))
    for name in code.get("chromium_preferences", []):
        if f'"{name}"' not in privacy:
            problems.append(f"PRIV-CHR-1 ChromiumPrivacy.swift: {name} is no longer applied")

    # PRIV-GATE-1: the net log switch exists for self-tests only: every
    # mention of it in main.swift is inside the `if AppPaths.isSelfTest {` block.
    main = "\n".join(line for _, line in code_lines(swift.get("App/Sources/Sydora/main.swift", "")))
    start = main.find("if AppPaths.isSelfTest {")
    end = -1
    if start >= 0:
        depth = 0
        for position in range(main.index("{", start), len(main)):
            depth += {"{": 1, "}": -1}.get(main[position], 0)
            if depth == 0:
                end = position
                break
    for found in re.finditer(r"--netlog|log-net-log", main):
        if not (start <= found.start() <= end):
            problems.append("PRIV-GATE-1 main.swift: the net log must be read only inside the self-test block")
    return problems


def self_test():
    here = os.path.dirname(os.path.abspath(__file__))
    real = os.path.abspath(os.path.join(here, "../.."))
    clean = check(real)
    assert clean == [], clean
    mutations = [
        ("App/Sources/Sydora/Model/Library.swift", "var searchSuggestions = false", "var searchSuggestions = true", "PRIV-SEARCH-1"),
        ("App/Sources/Sydora/Model/ChromiumFetch.swift", "enum ChromiumFetch {", "enum ChromiumFetch {\n    static func x(_ p: OACProfile = .default) {}", "PRIV-NET-1"),
        ("App/Sources/Sydora/UI/CommandBar.swift", "import AppKit", "import AppKit\nlet leak = \"https://www.googleapis.com/x\"", "PRIV-HOST-1"),
        ("App/Sources/Sydora/UI/SidebarView.swift", "import AppKit", "import AppKit\nfunc f() { ChromiumFetch.publicResource(URL(string: \"https://clients1.google.com/x\")!) { _ in } }", "PRIV-HOST-1"),
        ("App/Sources/Sydora/UI/SidebarView.swift", "import AppKit", "import AppKit\nfunc hover() { GoogleAccounts.shared.check(\"Default\") }", "PRIV-ID-1"),
        ("App/Sources/Sydora/UI/SidebarView.swift", "import AppKit", "import AppKit\nfunc f(p: OACProfile) { p.fetchURL(\"https://x\") { _, _ in } }", "PRIV-NET-1"),
        ("App/Sources/Sydora/UI/SidebarView.swift", "import AppKit", "import AppKit\nfunc f(p: OACProfile) { p.fetchSiteURL(\"https://x\", headers: [:]) { _, _ in } }", "PRIV-NET-1"),
        ("App/Sources/Sydora/main.swift", "import AppKit", "import AppKit\nlet s = \"variations-server-url\"", "PRIV-TEL-1"),
        ("App/Sources/Sydora/UI/SidebarView.swift", "import AppKit", "import AppKit\nfunc hover(_ id: String) { let g = GoogleAccounts.shared; g.check(id) }", "PRIV-ID-1"),
        ("App/Sources/Sydora/UI/SidebarView.swift", "import AppKit", "import AppKit\nfunc f(_ p: OACProfile) async { _ = await ChromiumFetch\n    .authenticated(URL(string: \"https://x.googleapis.com\")!, as: p) }", "PRIV-NET-1"),
        ("App/Sources/Sydora/UI/SidebarView.swift", "import AppKit", "import AppKit\nlet door = ChromiumFetch.self", "PRIV-NET-1"),
        ("App/Sources/Sydora/UI/SidebarView.swift", "import AppKit", "import AppKit\nfunc f() { LiveFolders.shared.useFetch { _, _, _ in (nil, 0) } }", "PRIV-NET-1"),
        ("App/Sources/Sydora/UI/SidebarView.swift", "import AppKit", "import AppKit\nfunc f(_ o: OnboardingController, _ p: Profile) { o.checkAccounts(p) }", "PRIV-ID-1"),
        ("App/Sources/Sydora/Model/ChromiumPrivacy.swift", "\"signin.allowed\"", "\"signin.allowed.x\"", "PRIV-CHR-1"),
        ("App/Sources/Sydora/main.swift", "guard OACEngine.start(with: settings)", "if arguments.contains(\"--netlog\") {}\nguard OACEngine.start(with: settings)", "PRIV-GATE-1"),
    ]
    for path, old, new, expected in mutations:
        with tempfile.TemporaryDirectory() as temp:
            for folder in (SWIFT, ENGINE, "sydora/security"):
                shutil.copytree(os.path.join(real, folder), os.path.join(temp, folder))
            target = os.path.join(temp, path)
            text = open(target, encoding="utf-8").read()
            assert old in text, f"fixture anchor missing in {path}: {old}"
            open(target, "w", encoding="utf-8").write(text.replace(old, new, 1))
            found = check(temp)
            assert any(problem.startswith(expected) for problem in found), (expected, path, found)
    print(f"privacy_check self-test: ok ({len(mutations)} mutations caught)")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", default=os.path.abspath(os.path.join(os.path.dirname(__file__), "../..")))
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        return self_test()
    problems = check(args.root)
    for problem in problems:
        print(f"FAIL {problem}")
    print(f"privacy static check: {'PASS' if not problems else 'FAIL'} ({len(problems)} violations)")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
