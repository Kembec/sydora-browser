#!/usr/bin/env python3
"""The security fixes Chrome made between two of its versions.

    scripts/chrome-cves.py <from> <to> [--json]

Reads the Chrome Releases blog's posts "Stable Channel Update for Desktop"
(its feed, newest 100 stable posts) and lists the CVEs of every post for a
version after <from> up to and including <to>: one line per CVE,
"<severity> <CVE id>: <what>", most severe first. --json prints
{"cves": [{"id", "severity", "title", "post"}], "max": "<severity>" | null}.

A post names its version first, "158.0.8127.88/.89 for Windows/Mac": its
lowest one counts, so the post of the version OpenArch already runs on does
not count again. Chrome lists the CVEs of a version only in its stable post,
which comes a day or so after the version: until then a version may show
none.
"""

import html
import json
import re
import sys
import urllib.request

FEED = "https://chromereleases.googleblog.com/feeds/posts/default/-/Stable%20updates?alt=json&max-results=100"
SEVERITIES = ["Critical", "High", "Medium", "Low"]
VERSION = re.compile(r"\b(\d+)\.(\d+)\.(\d+)\.(\d+)\b")
CVE = re.compile(r"\b(" + "|".join(SEVERITIES) + r")\s+(CVE-\d{4}-\d+)\s*:\s*(.+?)\.(?:\s|$)")


def parse_version(text):
    match = VERSION.fullmatch(text)
    if not match:
        raise SystemExit(f"Not a Chrome version: {text}")
    return tuple(int(part) for part in match.groups())


def plain(content):
    return re.sub(r"\s+", " ", html.unescape(re.sub(r"<[^>]+>", " ", content)))


def posts(feed):
    for entry in feed.get("feed", {}).get("entry", []):
        title = entry.get("title", {}).get("$t", "")
        if "Desktop" not in title or "Extended" in title or "Stable" not in title:
            continue
        text = plain(entry.get("content", {}).get("$t", ""))
        first = VERSION.search(text)
        if not first:
            continue
        link = next((l["href"] for l in entry.get("link", []) if l.get("rel") == "alternate"), "")
        yield tuple(int(part) for part in first.groups()), text, link


def cves(feed, low, high):
    found = {}
    for version, text, link in posts(feed):
        if not (low < version <= high):
            continue
        for severity, cve, what in CVE.findall(text):
            found.setdefault(cve, {"id": cve, "severity": severity, "title": what.strip(), "post": link})
    return sorted(found.values(), key=lambda c: (SEVERITIES.index(c["severity"]), c["id"]))


def main(argv):
    args = [a for a in argv if not a.startswith("--")]
    if len(args) != 2:
        raise SystemExit(__doc__)
    low, high = parse_version(args[0]), parse_version(args[1])
    with urllib.request.urlopen(FEED, timeout=60) as response:
        feed = json.load(response)
    found = cves(feed, low, high)
    if "--json" in argv:
        print(json.dumps({"cves": found, "max": found[0]["severity"] if found else None}, indent=2))
    else:
        for cve in found:
            print(f"{cve['severity']} {cve['id']}: {cve['title']}")


if __name__ == "__main__":
    main(sys.argv[1:])
