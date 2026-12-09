#!/usr/bin/env python3
"""Is the pinned Chromium engine behind on security? Read-only, stdlib only.

    chromium_security.py status --pinned <version> [--platform mac]
                                [--fixtures DIR] [--now ISO-8601]
    chromium_security.py render [--markdown] <status.json>
    chromium_security.py compare <version a> <version b>

`status` reads two official sources and prints JSON:

  - Google's VersionHistory API (versionhistory.googleapis.com): the Chrome
    versions on the stable channel for the platform and when each one was
    served, which gives the current stable version;
  - the Chrome Releases blog's Atom feed (chromereleases.googleblog.com),
    posts "Stable Channel Update for Desktop": the versions each one ships,
    its CVE ids and severities, and whether Google says an exploit "exists
    in the wild".

From them it computes, for the pinned version: the latest stable, how many
milestones and patches behind it is, the security fixes released after it,
and the skew class with deadlines from the SLA targets (sydora/docs/
ENGINE-SECURITY.md), measured from the publication of each fix the pin
lacks.

Exit codes: 0 within the SLA targets, 1 a target is breached, 2 cannot
determine (a source unreachable, unparseable or changed, a bad argument, an
internal error). It fails closed: when a source fails it never reports 0.

--fixtures DIR reads saved responses instead of the network (tests):
versions-<n>.json, releases-<n>.json and feed-<n>.xml, n = page from 1.
--now fixes the clock (tests, reproducing a past run).

`render` turns a status JSON into a human summary, or with --markdown into
an issue body with public facts only (versions, CVE ids, severities, links
to the official posts). `compare` prints -1, 0 or 1 (numeric per component).
"""

import argparse
import datetime as dt
import html
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

SCHEMA = "sydora-chromium-security/1"
USER_AGENT = "sydora-security-check"
TIMEOUT_SECONDS = 20
MAX_BYTES = 16 * 1024 * 1024
MAX_VH_PAGES = 10
MAX_FEED_PAGES = 4
FEED_PAGE_SIZE = 50

VERSIONHISTORY = "https://versionhistory.googleapis.com/v1/chrome/platforms/{platform}/channels/stable"
# The blog's own host, its "Stable updates" label, redirect=false: without it
# the feed answers with a redirect to a third-party feed host over http.
FEED = ("https://chromereleases.googleblog.com/feeds/posts/default/-/Stable%20updates"
        "?redirect=false&max-results={size}&start-index={start}")
PLATFORMS = ("mac", "mac_arm64")

# SLA targets in hours (operational targets, not claims). Most urgent first.
CLASSES = [
    ("exploited", 24, "fix for a vulnerability exploited in the wild"),
    ("critical", 48, "Critical security fix"),
    ("security", 72, "other security fix"),
    ("milestone", 7 * 24, "new stable milestone"),
]
SLA_HOURS = {name: hours for name, hours, _ in CLASSES}
SEVERITIES = ["Critical", "High", "Medium", "Low", "Unknown"]

VERSION_RE = re.compile(r"^(\d{1,5})\.(\d{1,5})\.(\d{1,6})\.(\d{1,6})$")
POST_VERSION_RE = re.compile(r"\b(\d{2,4})\.(\d{1,5})\.(\d{1,6})\.(\d{1,6})((?:\s*/\s*\.?\d{1,6}\b)*)")
CVE_RE = re.compile(r"\bCVE-\d{4}-\d{4,}\b")
SEVERITY_RE = re.compile(r"\b(Critical|High|Medium|Low)\s+(CVE-\d{4}-\d{4,})\b")
WILD_RE = re.compile(r"exploits?\s+for\s+((?:CVE-\d{4}-\d{4,}(?:\s*,\s*|\s*,?\s*and\s+)?)+)\s*exists?\s+in\s+the\s+wild",
                     re.IGNORECASE)
DECLARED_RE = re.compile(r"This update includes (\d+) security fix", re.IGNORECASE)
PENDING_RE = re.compile(r"Security (?:changes|fixes)[^.]{0,40}will be updated", re.IGNORECASE)
TIME_RE = re.compile(r"^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,9}))?(Z|[+-]\d{2}:\d{2})$")
ATOM = "{http://www.w3.org/2005/Atom}"


class SourceError(Exception):
    """A source could not be read or did not look as expected."""


# ---------------------------------------------------------------- versions

def parse_version(text):
    match = VERSION_RE.fullmatch(str(text).strip())
    if not match:
        raise ValueError(f"not a Chrome version: {text!r}")
    return tuple(int(part) for part in match.groups())


def fmt_version(version):
    return ".".join(str(part) for part in version)


def compare(a, b):
    left, right = parse_version(a), parse_version(b)
    return (left > right) - (left < right)


# ---------------------------------------------------------------- time

def parse_time(text):
    match = TIME_RE.fullmatch(str(text).strip())
    if not match:
        raise ValueError(f"not an RFC 3339 time: {text!r}")
    year, month, day, hour, minute, second, frac, zone = match.groups()
    micro = int((frac or "0")[:6].ljust(6, "0"))
    if zone == "Z":
        tz = dt.timezone.utc
    else:
        sign = 1 if zone[0] == "+" else -1
        tz = dt.timezone(sign * dt.timedelta(hours=int(zone[1:3]), minutes=int(zone[4:6])))
    value = dt.datetime(int(year), int(month), int(day), int(hour), int(minute), int(second), micro, tz)
    return value.astimezone(dt.timezone.utc)


def iso(value):
    return value.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ") if value else None


# ---------------------------------------------------------------- fetching

class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise SourceError(f"{req.full_url}: unexpected redirect ({code}) to {newurl}")


class Fetcher:
    """Official sources over HTTPS, or saved responses from a directory."""

    def __init__(self, fixtures=None):
        self.fixtures = fixtures
        self.opener = urllib.request.build_opener(_NoRedirect())

    def get(self, url, fixture):
        if self.fixtures is not None:
            path = os.path.join(self.fixtures, fixture)
            try:
                with open(path, "rb") as handle:
                    data = handle.read(MAX_BYTES + 1)
            except OSError as error:
                raise SourceError(f"{url}: unreachable (fixture {fixture}: {error.strerror})")
        else:
            if not url.startswith("https://"):
                raise SourceError(f"{url}: refusing a non-HTTPS source")
            request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
            try:
                with self.opener.open(request, timeout=TIMEOUT_SECONDS) as response:
                    if response.status != 200:
                        raise SourceError(f"{url}: HTTP {response.status}")
                    data = response.read(MAX_BYTES + 1)
            except SourceError:
                raise
            except urllib.error.HTTPError as error:
                raise SourceError(f"{url}: HTTP {error.code}")
            except (urllib.error.URLError, OSError, ValueError) as error:
                raise SourceError(f"{url}: unreachable ({getattr(error, 'reason', error)})")
        if len(data) > MAX_BYTES:
            raise SourceError(f"{url}: response larger than {MAX_BYTES} bytes")
        if not data.strip():
            raise SourceError(f"{url}: empty response")
        return data


# ---------------------------------------------------------------- VersionHistory

def _vh_json(data, url, key):
    try:
        doc = json.loads(data.decode("utf-8"))
    except (UnicodeDecodeError, ValueError) as error:
        raise SourceError(f"{url}: malformed JSON ({error})")
    if not isinstance(doc, dict) or not isinstance(doc.get(key), list):
        raise SourceError(f"{url}: schema changed (no '{key}' list)")
    token = doc.get("nextPageToken", "")
    if token is not None and not isinstance(token, str):
        raise SourceError(f"{url}: schema changed (nextPageToken)")
    return doc[key], token or ""


def _vh_pages(fetcher, base, name, key):
    items, token = [], ""
    for page in range(1, MAX_VH_PAGES + 1):
        url = base + (f"&pageToken={urllib.parse.quote(token)}" if token else "")
        part, token = _vh_json(fetcher.get(url, f"{name}-{page}.json"), url, key)
        items.extend(part)
        if not token:
            return items, base
    raise SourceError(f"{base}: more than {MAX_VH_PAGES} pages")


def read_versionhistory(fetcher, platform, pinned):
    floor = urllib.parse.quote(f"version>={max(pinned[0] - 1, 0)}.0.0.0")
    root = VERSIONHISTORY.format(platform=platform)
    versions_url = f"{root}/versions?filter={floor}"
    releases_url = f"{root}/versions/all/releases?filter={floor}"

    raw_versions, _ = _vh_pages(fetcher, versions_url, "versions", "versions")
    versions = set()
    prefix = f"chrome/platforms/{platform}/channels/stable/versions/"
    for item in raw_versions:
        if not isinstance(item, dict):
            raise SourceError(f"{versions_url}: schema changed (version entry)")
        try:
            version = parse_version(item.get("version", ""))
        except ValueError as error:
            raise SourceError(f"{versions_url}: schema changed ({error})")
        if item.get("name") != prefix + fmt_version(version):
            raise SourceError(f"{versions_url}: schema changed (name {item.get('name')!r})")
        versions.add(version)
    if not versions:
        raise SourceError(f"{versions_url}: no stable versions at or near milestone {pinned[0]}")

    raw_releases, _ = _vh_pages(fetcher, releases_url, "releases", "releases")
    releases = []
    for item in raw_releases:
        try:
            version = parse_version(item["version"])
            serving = item["serving"]
            start = parse_time(serving["startTime"])
            end = parse_time(serving["endTime"]) if serving.get("endTime") else None
            fraction = float(item.get("fraction", 0))
        except (KeyError, TypeError, ValueError) as error:
            raise SourceError(f"{releases_url}: schema changed (release entry: {error})")
        if not 0 <= fraction <= 1:
            raise SourceError(f"{releases_url}: schema changed (fraction {fraction})")
        releases.append({"version": version, "start": start, "end": end, "fraction": fraction})
    if not releases:
        raise SourceError(f"{releases_url}: no releases")
    return versions, releases, [versions_url, releases_url]


def first_served(releases, version):
    """When a version first reached users on stable (fraction > 0)."""
    starts = [r["start"] for r in releases if r["version"] == version and r["fraction"] > 0]
    return min(starts) if starts else None


def latest_stable(releases, now):
    serving = [r["version"] for r in releases
               if r["fraction"] > 0 and r["start"] <= now and (r["end"] is None or r["end"] > now)]
    if not serving:
        raise SourceError("VersionHistory: no stable release is being served now")
    return max(serving)


# ---------------------------------------------------------------- blog feed

def _plain(markup):
    return re.sub(r"\s+", " ", html.unescape(re.sub(r"<[^>]+>", " ", markup or ""))).strip()


def _post_versions(text):
    """Versions a post ships: '158.0.8127.107/.108 for Windows and Mac'."""
    intro = text
    for marker in ("Security Fixes", "contains a number of fixes", "A full list of changes"):
        cut = intro.find(marker)
        if cut > 0:
            intro = intro[:cut]
    intro = intro[:800]
    found = set()
    for match in POST_VERSION_RE.finditer(intro):
        base = tuple(int(part) for part in match.groups()[:4])
        found.add(base)
        for extra in re.findall(r"\d+", match.group(5) or ""):
            found.add(base[:3] + (int(extra),))
    return found


def parse_feed_page(data, url):
    try:
        text = data.decode("utf-8") if isinstance(data, bytes) else data
    except UnicodeDecodeError as error:
        raise SourceError(f"{url}: not UTF-8 ({error})")
    head = text[:4096]
    if "<!DOCTYPE" in head.upper() or "<!ENTITY" in text.upper():
        raise SourceError(f"{url}: refusing XML with a DOCTYPE/ENTITY")
    try:
        root = ET.fromstring(text)
    except ET.ParseError as error:
        raise SourceError(f"{url}: malformed XML ({error})")
    if root.tag != ATOM + "feed":
        raise SourceError(f"{url}: schema changed (not an Atom feed)")
    entries = root.findall(ATOM + "entry")
    posts = []
    for entry in entries:
        title = re.sub(r"\s+", " ", (entry.findtext(ATOM + "title") or "")).strip()
        if title.lower() != "stable channel update for desktop":
            continue
        published_text = entry.findtext(ATOM + "published")
        content = entry.find(ATOM + "content")
        link = next((l.get("href") for l in entry.findall(ATOM + "link") if l.get("rel") == "alternate"), None)
        try:
            published = parse_time(published_text or "")
        except ValueError:
            raise SourceError(f"{url}: schema changed (post without a valid <published>)")
        if content is None or not (content.text or "").strip():
            raise SourceError(f"{url}: schema changed (post {published_text} without content)")
        if not link or not link.startswith("https://chromereleases.googleblog.com/"):
            raise SourceError(f"{url}: schema changed (post {published_text} without its blog link)")
        body = _plain(content.text)
        versions = _post_versions(body)
        if not versions:
            raise SourceError(f"{url}: schema changed (post {link} names no version)")
        posts.append(_security_of(body, published, link, versions))
    return len(entries), posts


def _security_of(body, published, link, versions):
    severity = {}
    for level, cve in SEVERITY_RE.findall(body):
        if cve not in severity or SEVERITIES.index(level) < SEVERITIES.index(severity[cve]):
            severity[cve] = level
    wild_text = " ".join(m.group(0) for m in WILD_RE.finditer(body))
    wild = set(CVE_RE.findall(wild_text))
    listed = set(CVE_RE.findall(WILD_RE.sub(" ", body)))
    cves = {cve: severity.get(cve, "Unknown") for cve in listed | wild}
    declared = DECLARED_RE.search(body)
    anomalies = []
    if "in the wild" in body.lower() and not wild:
        anomalies.append(f"{link}: says 'in the wild' but names no CVE in a form this tool reads")
    if declared and int(declared.group(1)) > 0 and not cves:
        anomalies.append(f"{link}: declares {declared.group(1)} security fixes but lists no CVE this tool reads")
    return {
        "published": published,
        "link": link,
        "versions": sorted(versions),
        "min": min(versions),
        "max": max(versions),
        "cves": cves,
        "wild": wild,
        "pending": bool(PENDING_RE.search(body)) and not cves,
        "anomalies": anomalies,
    }


def read_feed(fetcher, pinned):
    posts, urls = [], []
    for page in range(1, MAX_FEED_PAGES + 1):
        url = FEED.format(size=FEED_PAGE_SIZE, start=1 + (page - 1) * FEED_PAGE_SIZE)
        urls.append(url)
        entries, page_posts = parse_feed_page(fetcher.get(url, f"feed-{page}.xml"), url)
        if entries == 0:
            if page == 1:
                raise SourceError(f"{url}: empty feed")
            break
        if page == 1 and not page_posts:
            raise SourceError(f"{url}: no 'Stable Channel Update for Desktop' post (schema changed?)")
        posts.extend(page_posts)
        if any(p["min"] <= pinned for p in posts):
            return posts, urls
    raise SourceError(f"the blog feed ({len(urls)} page(s)) does not reach back to a post at or before "
                      f"{fmt_version(pinned)}: the fixes since then cannot be listed completely")


# ---------------------------------------------------------------- analysis

def classify(fix):
    if fix["in_the_wild"]:
        return "exploited"
    if fix["severity"] == "Critical":
        return "critical"
    return "security"


def analyse(pinned, platform, now, fetcher):
    versions, releases, vh_urls = read_versionhistory(fetcher, platform, pinned)
    posts, feed_urls = read_feed(fetcher, pinned)
    # Only what was public at `now` (matters with --now in the past).
    posts = [p for p in posts if p["published"] <= now]
    future = {r["version"] for r in releases if r["start"] > now} - {r["version"] for r in releases if r["start"] <= now}
    versions = versions - future
    releases = [r for r in releases if r["start"] <= now]
    errors = [a for p in posts if p["min"] > pinned for a in p["anomalies"]]
    warnings = [a for p in posts if p["min"] <= pinned for a in p["anomalies"]]

    stable = latest_stable(releases, now)
    newer = sorted(v for v in versions if v > pinned)
    if pinned not in versions:
        warnings.append(f"{fmt_version(pinned)} is not listed by VersionHistory for {platform} stable")
    if pinned > stable:
        warnings.append(f"the pin {fmt_version(pinned)} is newer than the stable being served ({fmt_version(stable)})")

    # A fix is in the pin when a post of the pin's milestone at or below it lists it.
    have = {cve for p in posts if p["min"][0] == pinned[0] and p["min"] <= pinned for cve in p["cves"]}
    fixes = {}
    for post in sorted((p for p in posts if p["min"] > pinned), key=lambda p: (p["published"], p["min"])):
        for cve, level in post["cves"].items():
            if cve in have:
                continue
            fix = fixes.get(cve)
            if fix is None:
                fixes[cve] = fix = {"cve": cve, "severity": level, "in_the_wild": False,
                                    "fixed_in": post["min"], "published": post["published"],
                                    "post": post["link"]}
            if SEVERITIES.index(level) < SEVERITIES.index(fix["severity"]):
                fix["severity"] = level
            fix["fixed_in"] = min(fix["fixed_in"], post["min"])
            fix["in_the_wild"] = fix["in_the_wild"] or cve in post["wild"]

    missing = []
    for fix in fixes.values():
        cls = classify(fix)
        deadline = fix["published"] + dt.timedelta(hours=SLA_HOURS[cls])
        missing.append({
            "cve": fix["cve"], "severity": fix["severity"], "in_the_wild": fix["in_the_wild"],
            "fixed_in": fmt_version(fix["fixed_in"]), "published": iso(fix["published"]),
            "class": cls, "deadline": iso(deadline), "overdue": now > deadline, "post": fix["post"],
        })
    missing.sort(key=lambda f: (f["deadline"], SEVERITIES.index(f["severity"]), f["cve"]))

    milestone = None
    if stable[0] > pinned[0]:
        promoted = [p for p in posts if p["min"][0] > pinned[0]]
        start = source = None
        first_major = pinned[0] + 1
        if promoted:
            first = min(promoted, key=lambda p: p["published"])
            start, source, first_major = first["published"], first["link"], first["min"][0]
        else:
            # No promotion post yet: count the milestone once VersionHistory
            # serves it to at least half of a rollout group; an early-stable
            # rollout to a few percent alone does not start the clock.
            wide = [r for r in releases if r["version"][0] > pinned[0] and r["fraction"] >= 0.5]
            if wide:
                first = min(wide, key=lambda r: r["start"])
                start, source, first_major = first["start"], "versionhistory", first["version"][0]
            else:
                top = max(r["fraction"] for r in releases if r["version"][0] > pinned[0])
                warnings.append(f"milestone {stable[0]} is in an early-stable rollout only "
                                f"(largest fraction {top:g}); its 7-day target starts at its promotion")
        if start is not None:
            deadline = start + dt.timedelta(hours=SLA_HOURS["milestone"])
            milestone = {"milestone": first_major, "latest_milestone": stable[0], "first_published": iso(start),
                         "deadline": iso(deadline), "overdue": now > deadline, "source": source}

    items = [(f["class"], f["deadline"], f["overdue"]) for f in missing]
    if milestone:
        items.append(("milestone", milestone["deadline"], milestone["overdue"]))
    order = [name for name, _, _ in CLASSES]
    skew = min((c for c, _, _ in items), key=order.index) if items else "none"
    overdue = [i for i in items if i[2]]

    counts = {level: sum(1 for f in missing if f["severity"] == level) for level in SEVERITIES}
    counts.update(total=len(missing), in_the_wild=sum(1 for f in missing if f["in_the_wild"]),
                  overdue=sum(1 for f in missing if f["overdue"]))
    covered = {v for p in posts for v in p["versions"]}
    result = {
        "latest_stable": fmt_version(stable),
        "latest_stable_first_served": iso(first_served(releases, stable)),
        "pinned_first_served": iso(first_served(releases, pinned)),
        "pinned_known": pinned in versions,
        "milestones_behind": max(stable[0] - pinned[0], 0),
        "patches_behind": sum(1 for v in newer if v[0] == pinned[0]),
        "versions_behind": len([v for v in newer if v <= stable]),
        "skew_class": skew,
        "earliest_deadline": min((d for _, d, _ in items), default=None),
        "breached_classes": sorted({c for c, _, _ in overdue}, key=order.index),
        "counts": counts,
        "missing_fixes": missing,
        "milestone": milestone,
        "pending_security_notes": [
            {"versions": [fmt_version(v) for v in p["versions"]], "published": iso(p["published"]), "post": p["link"]}
            for p in posts if p["min"] > pinned and p["pending"]],
        "unannotated_versions": [fmt_version(v) for v in newer if v <= stable and v not in covered],
        "sources": vh_urls + feed_urls,
    }
    status = "breached" if overdue else ("pending" if items else "current")
    return result, errors, warnings, status


def status_command(args):
    now = dt.datetime.now(dt.timezone.utc)
    report = {"schema": SCHEMA, "checked_at": iso(now), "platform": args.platform, "pinned": args.pinned,
              "sla_hours": dict(SLA_HOURS), "status": "unknown", "exit_code": 2, "errors": [], "warnings": []}
    try:
        if args.now:
            now = parse_time(args.now)
            report["checked_at"] = iso(now)
        pinned = parse_version(args.pinned)
        result, errors, warnings, status = analyse(pinned, args.platform, now, Fetcher(args.fixtures))
        report.update(result)
        report["warnings"] = warnings
        report["errors"] = errors
        if errors:
            status = "unknown"
        report["status"] = status
        report["exit_code"] = {"current": 0, "pending": 0, "breached": 1}.get(status, 2)
    except SourceError as error:
        report["errors"].append(str(error))
    except ValueError as error:
        report["errors"].append(f"bad input: {error}")
    except Exception as error:  # noqa: BLE001 - self-monitoring: a crash is "cannot determine"
        report["errors"].append(f"internal error: {type(error).__name__}: {error}")
    print(json.dumps(report, indent=2, sort_keys=False))
    return report["exit_code"]


# ---------------------------------------------------------------- rendering

def _hours_left(deadline, checked):
    try:
        delta = parse_time(deadline) - parse_time(checked)
    except (TypeError, ValueError):
        return ""
    hours = delta.total_seconds() / 3600
    return f"{hours:.0f} h left" if hours >= 0 else f"{-hours:.0f} h overdue"


def render_text(report):
    lines = [f"Chromium security: {report.get('status', 'unknown').upper()} (exit {report.get('exit_code', 2)})",
             f"Pinned {report.get('pinned')}  latest stable ({report.get('platform')}) {report.get('latest_stable', '?')}"]
    if "milestones_behind" in report:
        lines.append(f"Behind: {report['milestones_behind']} milestone(s), {report['patches_behind']} patch(es) "
                     f"on its milestone, {report['versions_behind']} stable version(s) in all")
        counts = report["counts"]
        lines.append("Missing fixes: {total} (Critical {Critical}, High {High}, Medium {Medium}, Low {Low}, "
                     "Unknown {Unknown}; in the wild {in_the_wild}; overdue {overdue})".format(**counts))
        lines.append(f"Skew class: {report['skew_class']}; earliest deadline {report.get('earliest_deadline') or '-'}")
        if report.get("milestone"):
            m = report["milestone"]
            lines.append(f"Milestone {m['milestone']} (latest {m['latest_milestone']}) on stable since {m['first_published']}: "
                         f"deadline {m['deadline']} ({_hours_left(m['deadline'], report['checked_at'])})")
        urgent = [f for f in report["missing_fixes"] if f["class"] in ("exploited", "critical") or f["overdue"]]
        for fix in urgent[:15]:
            lines.append(f"  {fix['severity']:<8} {fix['cve']}{' (in the wild)' if fix['in_the_wild'] else ''} "
                         f"fixed in {fix['fixed_in']}, deadline {fix['deadline']} "
                         f"({_hours_left(fix['deadline'], report['checked_at'])})")
        if len(urgent) > 15:
            lines.append(f"  ... and {len(urgent) - 15} more")
        for note in report.get("pending_security_notes", []):
            lines.append(f"Security notes not published yet for {'/'.join(note['versions'])}: {note['post']}")
        if report.get("unannotated_versions"):
            lines.append("Newer stable versions without a desktop post: " + ", ".join(report["unannotated_versions"]))
    for error in report.get("errors", []):
        lines.append(f"ERROR: {error}")
    for warning in report.get("warnings", []):
        lines.append(f"warning: {warning}")
    return "\n".join(lines)


def render_markdown(report):
    out = [f"Checked {report.get('checked_at')}: **{report.get('status', 'unknown')}** "
           f"(exit {report.get('exit_code', 2)}).", ""]
    out.append(f"- Pinned engine: `{report.get('pinned')}` (`sydora/engine.lock`)")
    out.append(f"- Latest Chrome stable ({report.get('platform')}): `{report.get('latest_stable', 'unknown')}`")
    if "milestones_behind" in report:
        c = report["counts"]
        out.append(f"- Behind: {report['milestones_behind']} milestone(s), {report['patches_behind']} patch(es)")
        out.append(f"- Missing security fixes: {c['total']} (Critical {c['Critical']}, High {c['High']}, "
                   f"Medium {c['Medium']}, Low {c['Low']}, Unknown {c['Unknown']}); "
                   f"exploited in the wild: {c['in_the_wild']}; past deadline: {c['overdue']}")
        out.append(f"- Skew class: `{report['skew_class']}`; earliest deadline {report.get('earliest_deadline') or '-'}")
        if report.get("milestone"):
            m = report["milestone"]
            out.append(f"- New milestone {m['milestone']} (latest {m['latest_milestone']}) on stable since "
                       f"{m['first_published']}: deadline {m['deadline']}"
                       f"{' (overdue)' if m['overdue'] else ''}")
        shown = [f for f in report["missing_fixes"] if f["overdue"] or f["class"] in ("exploited", "critical")]
        if shown:
            out += ["", "| CVE | Severity | In the wild | Fixed in | Published | Deadline | Post |",
                    "|---|---|---|---|---|---|---|"]
            for f in shown[:60]:
                out.append(f"| {f['cve']} | {f['severity']} | {'yes' if f['in_the_wild'] else ''} | {f['fixed_in']} "
                           f"| {f['published']} | {f['deadline']}{' (overdue)' if f['overdue'] else ''} "
                           f"| [post]({f['post']}) |")
            if len(shown) > 60:
                out.append(f"\n... and {len(shown) - 60} more (see the run's JSON).")
    if report.get("errors"):
        out += ["", "Errors (the watch cannot determine the status until these are fixed):"]
        out += [f"- {e}" for e in report["errors"]]
    out += ["", "Targets and procedure: `sydora/docs/ENGINE-SECURITY.md`. "
            "Sources: Google's VersionHistory API and the Chrome Releases blog."]
    return "\n".join(out)


def render_command(args):
    try:
        with open(args.report, encoding="utf-8") as handle:
            report = json.load(handle)
        if not isinstance(report, dict) or report.get("schema") != SCHEMA:
            raise ValueError("not a status report of this tool")
    except (OSError, ValueError) as error:
        print(f"cannot read {args.report}: {error}", file=sys.stderr)
        return 2
    print(render_markdown(report) if args.markdown else render_text(report))
    return 0


# ---------------------------------------------------------------- main

def main(argv):
    parser = argparse.ArgumentParser(description="Chromium security skew of a pinned engine.")
    sub = parser.add_subparsers(dest="command", required=True)
    status = sub.add_parser("status", help="compute the skew; JSON on stdout")
    status.add_argument("--pinned", required=True)
    status.add_argument("--platform", default="mac", choices=PLATFORMS)
    status.add_argument("--fixtures")
    status.add_argument("--now")
    render = sub.add_parser("render", help="human summary or issue body of a status JSON")
    render.add_argument("--markdown", action="store_true")
    render.add_argument("report")
    cmp_parser = sub.add_parser("compare", help="-1, 0 or 1")
    cmp_parser.add_argument("a")
    cmp_parser.add_argument("b")
    args = parser.parse_args(argv)
    if args.command == "status":
        return status_command(args)
    if args.command == "render":
        return render_command(args)
    try:
        print(compare(args.a, args.b))
    except ValueError as error:
        print(error, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
