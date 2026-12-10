#!/usr/bin/env python3
"""Symbolicates the engine's frames in a macOS crash report (.ips).

    python3 -I scripts/symbolicate-ips.py <report.ips> <dSYM dir>... [--all-threads]

A Sydora crash inside Chrome's framework reads "Chromium Framework ChromeMain
+ <huge offset>": the shipped framework is stripped. With the engine's dSYMs
(scripts/chromium-engine-symbols.sh fetch), this finds the dSYM whose UUID
matches each image of the report and asks atos for the function at each frame
of the crashed thread (and of lastExceptionBacktrace, for an abort), or of
every thread with --all-threads. Frames of images without a matching dSYM
keep the report's own symbol. See sydora/docs/ENGINE.md, "Symbols and crash
reports".

Exit codes: 0 done (at least one frame symbolicated), 1 no dSYM matches any
image of the report (the engine was built before symbols were published, or
the wrong release's dSYMs), 2 bad usage or an unreadable report.
"""

import json
import pathlib
import subprocess
import sys

USAGE = "usage: python3 -I scripts/symbolicate-ips.py <report.ips> <dSYM dir>... [--all-threads]"


def load_report(path):
    """An .ips is a JSON header line followed by a JSON body."""
    text = pathlib.Path(path).read_text(encoding="utf-8", errors="replace")
    header_line, _, body = text.partition("\n")
    try:
        header = json.loads(header_line)
        report = json.loads(body)
    except json.JSONDecodeError as err:
        raise ValueError(f"{path} is not a JSON crash report (.ips): {err}") from err
    return header, report


def dsym_files(dirs):
    """UUID (upper case) -> DWARF file, for every *.dSYM under dirs."""
    found = {}
    for top in dirs:
        for dsym in sorted(pathlib.Path(top).rglob("*.dSYM")):
            dwarf_dir = dsym / "Contents" / "Resources" / "DWARF"
            if not dwarf_dir.is_dir():
                continue
            for dwarf in sorted(dwarf_dir.iterdir()):
                out = subprocess.run(["dwarfdump", "--uuid", str(dwarf)],
                                     capture_output=True, text=True, check=False).stdout
                for line in out.splitlines():
                    parts = line.split()
                    if len(parts) >= 3 and parts[0] == "UUID:":
                        found.setdefault(parts[1].upper(), (dwarf, parts[2].strip("()")))
    return found


def atos(dwarf, arch, base, addresses):
    """Symbols for addresses (absolute, in the crashed process) of one image."""
    cmd = ["atos", "-o", str(dwarf), "-arch", arch, "-l", hex(base)] + [hex(a) for a in addresses]
    out = subprocess.run(cmd, capture_output=True, text=True, check=False).stdout.splitlines()
    return out if len(out) == len(addresses) else [None] * len(addresses)


def backtraces(report, all_threads):
    """(title, frames) of the threads to symbolicate."""
    threads = report.get("threads", [])
    faulting = report.get("faultingThread")
    chosen = []
    if "lastExceptionBacktrace" in report:
        chosen.append(("Last exception backtrace", report["lastExceptionBacktrace"]))
    for index, thread in enumerate(threads):
        if all_threads or index == faulting or thread.get("triggered"):
            name = thread.get("name") or thread.get("queue") or ""
            mark = " (crashed)" if index == faulting or thread.get("triggered") else ""
            chosen.append((f"Thread {index}{mark} {name}".rstrip(), thread.get("frames", [])))
    return chosen


def main(argv):
    args = [a for a in argv if a != "--all-threads"]
    if len(args) < 2 or any(a.startswith("-") for a in args):
        print(USAGE, file=sys.stderr)
        return 2
    try:
        header, report = load_report(args[0])
    except (OSError, ValueError) as err:
        print(err, file=sys.stderr)
        return 2
    images = report.get("usedImages", [])
    dsyms = dsym_files(args[1:])
    matched = {}
    for index, image in enumerate(images):
        uuid = (image.get("uuid") or "").upper()
        if uuid in dsyms:
            matched[index] = dsyms[uuid]
    print(f"{header.get('app_name', report.get('procName', '?'))} {header.get('app_version', '')}"
          f" ({header.get('build_version', '')}), {report.get('exception', {}).get('type', '')}"
          f" {report.get('exception', {}).get('subtype', '')}".rstrip())
    for index, (dwarf, _) in sorted(matched.items()):
        print(f"  {images[index].get('name')} {images[index].get('uuid')} -> {dwarf}")
    if not matched:
        wanted = ", ".join(f"{i.get('name')} {i.get('uuid')}" for i in images
                           if "Chromium" in (i.get("name") or ""))
        print(f"No dSYM matches this report's images (engine images: {wanted or 'none'}).", file=sys.stderr)
        return 1
    for title, frames in backtraces(report, "--all-threads" in argv):
        # One atos call per image.
        symbols = {}
        by_image = {}
        for n, frame in enumerate(frames):
            index = frame.get("imageIndex")
            if index in matched:
                by_image.setdefault(index, []).append(n)
        for index, ns in by_image.items():
            base = images[index]["base"]
            arch = images[index].get("arch") or matched[index][1]
            names = atos(matched[index][0], arch, base, [base + frames[n]["imageOffset"] for n in ns])
            symbols.update(zip(ns, names))
        print(f"\n{title}")
        for n, frame in enumerate(frames):
            index = frame.get("imageIndex", -1)
            image = images[index] if 0 <= index < len(images) else {}
            address = image.get("base", 0) + frame.get("imageOffset", 0)
            symbol = symbols.get(n)
            if not symbol:
                symbol = frame.get("symbol", "???")
                if "symbolLocation" in frame:
                    symbol += f" + {frame['symbolLocation']}"
            print(f"{n:<3} {(image.get('name') or '???'):<30} 0x{address:016x} {symbol}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
