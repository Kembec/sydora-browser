#!/usr/bin/env python3
"""Checks that Sydora's security standard is enforced, not only written.

    python3 sydora/tools/security_standard.py [--root DIR]

Rules (each failure is printed; exit 1 when any fails, 2 on a broken
registry):
  registry          sydora/security/controls.json parses; ids are unique;
                    every status is known; a control that is not enforced
                    names its gap; every verifier path exists; every rule
                    named by a verifier is one of the rules below.
  standard          every control id appears in STANDARD.md, and STANDARD.md
                    names no control the registry lacks.
  threats           every threat in THREAT-MODEL.md (### T-…) is covered by at
                    least one control, and controls name only known threats.
  chromium-exceptions
                    every switch Sydora gives Chromium in main.swift is in
                    chromium-exceptions.json with a reason and compensating
                    control, and every registered switch still exists.
  forbidden-switches
                    no source under App/, engine/, sydora/scripts, sydora/dev
                    or scripts/ sets a switch that weakens the sandbox, site
                    isolation, TLS or Safe Browsing. Comment lines are not
                    code; a line that must name one (a test of the attack)
                    says "security-standard: allow".
  extension-permissions
                    the built-in extension's permissions, host permissions and
                    content scripts equal extension-permissions.json.
  no-latest         no `@latest` executable dependency in the app's sources.
  telemetry-off     remote feature switches stay off in the product's brand.
Standard library only (CI compiles sydora/tools/*.py).
"""
import argparse
import json
import os
import re
import sys

STATUSES = {"enforced", "partial", "inherited", "planned", "n/a"}
RULES = {"forbidden-switches", "chromium-exceptions", "extension-permissions", "no-latest", "telemetry-off"}


class Check:
    def __init__(self, root):
        self.root = root
        self.failures = []

    def fail(self, rule, message):
        self.failures.append(f"{rule}: {message}")

    def path(self, *parts):
        return os.path.join(self.root, *parts)

    def read(self, *parts):
        with open(self.path(*parts), encoding="utf-8") as handle:
            return handle.read()

    def load(self, *parts):
        return json.loads(self.read(*parts))


def check_registry(check, controls):
    seen = set()
    for control in controls:
        cid = control.get("id", "")
        if not re.fullmatch(r"SEC-[A-Z]+-\d+", cid):
            check.fail("registry", f"bad control id {cid!r}")
        if cid in seen:
            check.fail("registry", f"duplicate control id {cid}")
        seen.add(cid)
        for key in ("domain", "guarantee", "status", "threats", "verifiers"):
            if key not in control:
                check.fail("registry", f"{cid}: missing {key}")
        status = control.get("status")
        if status not in STATUSES:
            check.fail("registry", f"{cid}: unknown status {status!r}")
        if status != "enforced" and not control.get("gap"):
            check.fail("registry", f"{cid}: status {status} needs a gap saying what is missing")
        if status in ("enforced", "partial") and not control.get("verifiers"):
            check.fail("registry", f"{cid}: status {status} needs at least one verifier")
        for verifier in control.get("verifiers", []):
            kind = verifier.get("kind")
            if kind == "test":
                if not os.path.exists(check.path(verifier.get("path", ""))):
                    check.fail("registry", f"{cid}: verifier {verifier.get('path')} does not exist")
            elif kind == "rule":
                if verifier.get("rule") not in RULES:
                    check.fail("registry", f"{cid}: unknown rule {verifier.get('rule')!r}")
            else:
                check.fail("registry", f"{cid}: unknown verifier kind {kind!r}")
    return seen


def check_standard(check, ids):
    text = check.read("sydora", "security", "STANDARD.md")
    named = set(re.findall(r"\bSEC-[A-Z]+-\d+\b", text))
    for cid in sorted(ids - named):
        check.fail("standard", f"{cid} is in controls.json but not in STANDARD.md")
    for cid in sorted(named - ids):
        check.fail("standard", f"STANDARD.md names {cid}, which controls.json lacks")


def check_threats(check, controls):
    text = check.read("sydora", "security", "THREAT-MODEL.md")
    threats = set(re.findall(r"^###\s+(T-[A-Z]+)\b", text, re.M))
    if not threats:
        check.fail("threats", "THREAT-MODEL.md lists no threats (### T-…)")
    covered = set()
    for control in controls:
        for threat in control.get("threats", []):
            if threat not in threats:
                check.fail("threats", f"{control.get('id')} names unknown threat {threat}")
            covered.add(threat)
    for threat in sorted(threats - covered):
        check.fail("threats", f"{threat} has no control")


STRING = re.compile(r'"((?:[^"\\]|\\.)*)"')
SWITCHES = re.compile(r"\bextraSwitches\b")
SWITCH_SOURCE = ("App", "Sources", "OpenArch", "main.swift")


def swift_code(source):
    """|source| with comments blanked (strings kept, offsets and lines unchanged)."""
    out, i, n = list(source), 0, len(source)
    while i < n:
        if source.startswith("//", i):
            j = source.find("\n", i)
            j = n if j < 0 else j
            out[i:j] = " " * (j - i)
            i = j
        elif source.startswith("/*", i):
            j = source.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out[i:j] = [c if c == "\n" else " " for c in source[i:j]]
            i = j
        elif source[i] == '"':
            i += 1
            while i < n and source[i] not in '"\n':
                i += 2 if source[i] == "\\" else 1
            i += 1
        else:
            i += 1
    return "".join(out)


def literal_list(code, start):
    """The body of the [...] that opens at code[start], and the index after it."""
    depth, i = 0, start
    while i < len(code):
        c = code[i]
        if c == '"':
            i += 1
            while i < len(code) and code[i] not in '"\n':
                i += 2 if code[i] == "\\" else 1
        elif c in "[(":
            depth += 1
        elif c in "])":
            depth -= 1
            if depth == 0:
                return code[start + 1:i], i + 1
        i += 1
    return None, len(code)


def top_level_items(body):
    items, depth, current, i = [], 0, "", 0
    while i < len(body):
        c = body[i]
        if c == '"':
            j = i + 1
            while j < len(body) and body[j] not in '"\n':
                j += 2 if body[j] == "\\" else 1
            current += body[i:j + 1]
            i = j + 1
            continue
        if c in "[(":
            depth += 1
        elif c in "])":
            depth -= 1
        if c == "," and depth == 0:
            items.append(current)
            current = ""
        else:
            current += c
        i += 1
    if current.strip():
        items.append(current)
    return [item.strip() for item in items]


ASSIGN = re.compile(r"\s*(\+?=)\s*")
REMOVE_ALL = re.compile(r"\s*\.removeAll\(\s*\)")


def switches_in(source, problems=None):
    """Chromium switches main.swift sets. Every change to extraSwitches must be
    `= [...]` or `+= [...]` of string literals (an element may go on with
    `+ expression`, e.g. a path) or `.removeAll()`: anything else could add a
    switch the registry never sees, and is reported in |problems|."""
    problems = [] if problems is None else problems
    code, found = swift_code(source), []
    for match in SWITCHES.finditer(code):
        line = code.count("\n", 0, match.start()) + 1
        rest = match.end()
        if REMOVE_ALL.match(code, rest):
            continue
        assign = ASSIGN.match(code, rest)
        if not assign or not code.startswith("[", assign.end()):
            problems.append(f"main.swift:{line} changes extraSwitches in a form the check cannot read "
                            "(not a literal list: use = [...] or += [...] of strings)")
            continue
        body, _ = literal_list(code, assign.end())
        if body is None:
            problems.append(f"main.swift:{line}: unterminated extraSwitches list")
            continue
        for item in top_level_items(body):
            if not item.startswith('"'):
                problems.append(f"main.swift:{line}: extraSwitches element {item[:40]!r} is not a string literal")
                continue
            found.extend(STRING.findall(item))
    return found


def switches_elsewhere(check):
    """Swift files other than main.swift that touch extraSwitches."""
    main = os.path.normpath(check.path(*SWITCH_SOURCE))
    for file in source_files(check, ["App/Sources"]):
        if not file.endswith(".swift") or os.path.normpath(file) == main:
            continue
        with open(file, encoding="utf-8", errors="ignore") as handle:
            code = swift_code(handle.read())
        for match in SWITCHES.finditer(code):
            line = code.count("\n", 0, match.start()) + 1
            yield f"{os.path.relpath(file, check.path())}:{line}"


def check_exceptions(check, registry):
    source = check.read(*SWITCH_SOURCE)
    problems = []
    used = switches_in(source, problems)
    for problem in problems:
        check.fail("chromium-exceptions", problem)
    for where in switches_elsewhere(check):
        check.fail("chromium-exceptions", f"{where} sets Chromium switches outside main.swift, where the check reads them")
    registered = {entry["switch"]: entry for entry in registry.get("exceptions", [])}
    for entry in registered.values():
        for key in ("reason", "compensating", "scope"):
            if not entry.get(key):
                check.fail("chromium-exceptions", f"{entry['switch']}: missing {key}")
    for switch in used:
        if switch not in registered:
            check.fail("chromium-exceptions", f"main.swift sets {switch!r}, which chromium-exceptions.json does not register")
    for switch in registered:
        if switch not in used:
            check.fail("chromium-exceptions", f"{switch!r} is registered but main.swift no longer sets it")


SOURCE_DIRS = ["App/Sources", "engine", "sydora/scripts", "sydora/dev", "scripts"]
SOURCE_EXT = (".swift", ".m", ".mm", ".h", ".cc", ".sh", ".py", ".js", ".json", ".gn", ".env")


def source_files(check, dirs=SOURCE_DIRS):
    for base in dirs:
        top = check.path(base)
        for folder, _, files in os.walk(top):
            for name in files:
                if name.endswith(SOURCE_EXT):
                    yield os.path.join(folder, name)


COMMENT = re.compile(r"^\s*(//|#|\*|/\*|<!--)")
ALLOW = "security-standard: allow"


def scanned_lines(file):
    """Code lines of |file|: comments and lines marked ALLOW are skipped."""
    with open(file, encoding="utf-8", errors="ignore") as handle:
        for number, line in enumerate(handle, 1):
            if COMMENT.match(line) or ALLOW in line:
                continue
            yield number, line


def check_forbidden(check, registry):
    forbidden = registry.get("forbidden", [])
    pattern = re.compile(r"(?<![\w-])-{0,2}(" + "|".join(re.escape(f) for f in forbidden) + r")(?![\w-])")
    for file in source_files(check):
        try:
            for number, line in scanned_lines(file):
                match = pattern.search(line)
                if match:
                    rel = os.path.relpath(file, check.root)
                    check.fail("forbidden-switches", f"{rel}:{number} uses {match.group(1)!r}")
        except OSError:
            continue


def check_extension(check, registry):
    manifest = check.load(*registry["manifest"].split("/"))
    perms = set(manifest.get("permissions", []))
    hosts = set(manifest.get("host_permissions", []))
    want_perms, want_hosts = set(registry["permissions"]), set(registry["host_permissions"])
    for extra in sorted(perms - want_perms):
        check.fail("extension-permissions", f"manifest asks for permission {extra!r}, not justified in extension-permissions.json")
    for extra in sorted(hosts - want_hosts):
        check.fail("extension-permissions", f"manifest asks for host access {extra!r}, not justified")
    for gone in sorted((want_perms - perms) | (want_hosts - hosts)):
        check.fail("extension-permissions", f"{gone!r} is justified but the manifest no longer asks for it: update the registry")

    def key(script):
        return (tuple(script.get("js", [])), tuple(sorted(script.get("matches", []))), script.get("world", "ISOLATED"))

    have = {key(s) for s in manifest.get("content_scripts", [])}
    want = {key(s) for s in registry["content_scripts"]}
    for extra in sorted(have - want):
        check.fail("extension-permissions", f"content script {extra} is not justified")
    for gone in sorted(want - have):
        check.fail("extension-permissions", f"justified content script {gone} is no longer in the manifest")


def check_no_latest(check):
    pattern = re.compile(r"@latest\b")
    for file in source_files(check, ["App/Sources"]):
        for number, line in scanned_lines(file):
            if pattern.search(line):
                check.fail("no-latest", f"{os.path.relpath(file, check.root)}:{number} runs an unpinned @latest dependency")


def check_telemetry(check):
    brand = check.read("sydora", "brand.env")
    if "<key>SydoraFeatureSwitchesURL</key><string>off</string>" not in brand:
        check.fail("telemetry-off", "sydora/brand.env must set SydoraFeatureSwitchesURL to off")


def main(argv=None):
    parser = argparse.ArgumentParser(description="Checks that Sydora's security standard is enforced.")
    parser.add_argument("--root", default=os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))
    args = parser.parse_args(argv)
    check = Check(args.root)
    try:
        controls = check.load("sydora", "security", "controls.json")["controls"]
        exceptions = check.load("sydora", "security", "chromium-exceptions.json")
        extension = check.load("sydora", "security", "extension-permissions.json")
    except (OSError, ValueError, KeyError) as error:
        print(f"security-standard: cannot read the registry: {error}", file=sys.stderr)
        return 2
    ids = check_registry(check, controls)
    for name, run in (("standard", lambda: check_standard(check, ids)),
                      ("threats", lambda: check_threats(check, controls)),
                      ("chromium-exceptions", lambda: check_exceptions(check, exceptions)),
                      ("forbidden-switches", lambda: check_forbidden(check, exceptions)),
                      ("extension-permissions", lambda: check_extension(check, extension)),
                      ("no-latest", lambda: check_no_latest(check)),
                      ("telemetry-off", lambda: check_telemetry(check))):
        try:
            run()
        except (OSError, ValueError, KeyError) as error:
            check.fail(name, f"could not run: {error}")
    for failure in check.failures:
        print(f"FAIL {failure}")
    enforced = sum(1 for c in controls if c.get("status") == "enforced")
    print(f"security-standard: {len(controls)} controls ({enforced} enforced), {len(check.failures)} failure(s)")
    return 1 if check.failures else 0


if __name__ == "__main__":
    sys.exit(main())
