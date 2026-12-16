#!/usr/bin/env python3
"""Reads a Chromium net log and checks it against Sydora's egress registry.

Part of the privacy regression gate (sydora/docs/PRIVACY-CONSTITUTION.md,
RF-007). It reduces the log to an inventory of *hosts* (never paths,
queries, headers or bodies), classifies every host with
sydora/security/egress.json, and fails when:

  - a host is not in the registry (unknown traffic is a failure, not noise);
  - a host is registered as forbidden (the gate's scenarios contain no
    user action that would send data, so the whole run counts);
  - a host is optional or speculative and the run did not turn on its rule
    (--consented RULE,…);
  - the sentinel (text typed but never confirmed) appears anywhere in the log.

The report it writes contains only host names, counts, verdicts and, for a
host outside local/necessary/security, the traffic annotation hashes and
source types that asked for it, so it can be kept as evidence.

  privacy_netlog.py --netlog run.json --registry egress.json
                    [--sentinel TEXT] [--consented RULE,…] [--report out.json] [--report-only]
  privacy_netlog.py --self-test       (unit tests of this file, no browser)
"""
import argparse
import fnmatch
import json
import sys
from urllib.parse import urlsplit

URL_KEYS = {"url", "original_url", "new_url", "location", "initiator"}
HOST_KEYS = {"host", "hostname", "host_and_port"}
IGNORED_SCHEMES = {"data", "blob", "about", "chrome", "chrome-extension", "chrome-untrusted",
                   "devtools", "file", "filesystem"}


def load_netlog(text):
    """Parses a net log; a log cut short by a quit is repaired, not lost."""
    try:
        return json.loads(text)
    except json.JSONDecodeError:
        pass
    # Chromium writes {"constants": …, "events": [ … ,\n{…},\n and stops.
    cut = text.rstrip().rstrip(",")
    last = cut.rfind("\n{")
    for candidate in (cut, cut[:last].rstrip().rstrip(",") if last > 0 else cut):
        for tail in ("]}", "\n]}"):
            try:
                return json.loads(candidate + tail)
            except json.JSONDecodeError:
                continue
    raise ValueError("not a Chromium net log")


def host_of(value):
    """'https://a.b/x' → 'a.b'; 'a.b:443' → 'a.b'; None for local schemes."""
    if not isinstance(value, str) or not value or any(c.isspace() for c in value.strip()):
        return None  # "not an origin", "null" pairs and other descriptions
    if "://" in value or value.startswith(("data:", "blob:", "about:")):
        parts = urlsplit(value)
        if parts.scheme in IGNORED_SCHEMES:
            return None
        return (parts.hostname or "").lower() or None
    host = value.strip().lower()
    if host.startswith("["):  # [::1]:443
        return host.split("]")[0] + "]"
    return host.rsplit(":", 1)[0] if host.count(":") == 1 else host


def walk(value, found):
    if isinstance(value, dict):
        for key, inner in value.items():
            if key in URL_KEYS or key in HOST_KEYS:
                host = host_of(inner)
                if host:
                    found.add(host)
            else:
                walk(inner, found)
    elif isinstance(value, list):
        for inner in value:
            walk(inner, found)


def inventory(log):
    """{host: number of events that named it}."""
    counts = {}
    for event in log.get("events", []):
        found = set()
        walk(event.get("params", {}), found)
        for host in found:
            counts[host] = counts.get(host, 0) + 1
    return counts


def origins(log):
    """{host: {"annotations": [...], "sources": [...]}} — who asked for each host.

    Chromium logs a request's network traffic annotation (an integer hash of
    the requesting component's unique_id) on REQUEST_ALIVE and the URL on
    later events of the same source, so both are joined by source id. Only
    the hash and the source type name are kept: never a path or a query.
    """
    names = {v: k for k, v in (log.get("constants", {}).get("logSourceType") or {}).items()}
    by_source, hosts_of = {}, {}
    for event in log.get("events", []):
        source = event.get("source") or {}
        sid = source.get("id")
        params = event.get("params") or {}
        entry = by_source.setdefault(sid, {"annotations": set(), "type": names.get(source.get("type"), str(source.get("type")))})
        if isinstance(params.get("traffic_annotation"), int):
            entry["annotations"].add(params["traffic_annotation"])
        found = set()
        walk(params, found)
        for host in found:
            hosts_of.setdefault(host, set()).add(sid)
    result = {}
    for host, sids in hosts_of.items():
        annotations = sorted({a for sid in sids for a in by_source[sid]["annotations"]})
        sources = sorted({by_source[sid]["type"] for sid in sids})
        result[host] = {"annotations": annotations, "sources": sources}
    return result


def classify(host, registry):
    if host in registry.get("local", []):
        return {"class": "local", "rule": "local"}
    for rule in registry.get("rules", []):
        if any(fnmatch.fnmatchcase(host, pattern) for pattern in rule["hosts"]):
            return {"class": rule["class"], "rule": rule["id"]}
    return {"class": "unknown", "rule": None}


def check(log_text, registry, sentinel=None, consented=()):
    log = load_netlog(log_text)
    hosts = inventory(log)
    asked_by = origins(log)
    entries, failures = [], []
    for host in sorted(hosts):
        verdict = classify(host, registry)
        entry = {"host": host, "events": hosts[host], **verdict}
        if verdict["class"] not in ("local", "necessary", "security"):
            entry.update(asked_by.get(host, {"annotations": [], "sources": []}))
        entries.append(entry)
        if verdict["class"] == "unknown":
            failures.append(f"unregistered host {host}")
        elif verdict["class"] == "forbidden":
            failures.append(f"forbidden host {host} ({verdict['rule']})")
        elif verdict["class"] in ("optional", "speculative") and verdict["rule"] not in consented:
            failures.append(f"{verdict['class']} host {host} without consent in this run ({verdict['rule']})")
    leaked = 0
    if sentinel:
        leaked = log_text.lower().count(sentinel.lower())
        if leaked:
            failures.append(f"unconfirmed command-bar text left the browser ({leaked} log events)")
    return {"hosts": entries, "sentinel_hits": leaked, "failures": failures,
            "events": len(log.get("events", []))}


def validate_registry(registry):
    problems = []
    classes = {"necessary", "security", "optional", "speculative", "forbidden"}
    seen = set()
    for rule in registry.get("rules", []):
        rid = rule.get("id")
        if not rid or rid in seen:
            problems.append(f"rule without a unique id: {rule}")
        seen.add(rid)
        if rule.get("class") not in classes:
            problems.append(f"{rid}: class must be one of {sorted(classes)}")
        if not rule.get("hosts"):
            problems.append(f"{rid}: no hosts")
        if rule.get("class") != "forbidden" and not rule.get("purpose"):
            problems.append(f"{rid}: an allowed host needs a stated purpose")
        if rule.get("class") in {"optional", "speculative"} and not rule.get("consent"):
            problems.append(f"{rid}: optional traffic needs the setting or action that turns it on")
    return problems


def self_test():
    registry = {
        "local": ["127.0.0.1"],
        "rules": [
            {"id": "crl", "class": "security", "hosts": ["*.gvt1.com"], "purpose": "revocation"},
            {"id": "suggest", "class": "forbidden", "hosts": ["suggestqueries.google.com"]},
            {"id": "ddg", "class": "optional", "hosts": ["duckduckgo.com"], "purpose": "x"},
        ],
    }
    assert validate_registry(registry) == ["ddg: optional traffic needs the setting or action that turns it on"]
    log = {"constants": {}, "events": [
        {"type": 1, "params": {"url": "http://127.0.0.1:5000/page/a"}},
        {"type": 2, "params": {"host": "redirector.gvt1.com:443"}},
        {"type": 3, "params": {"url": "https://suggestqueries.google.com/complete/search?q=SECRET-x"}},
        {"type": 4, "params": {"nested": {"original_url": "https://unknown.example/"}}},
        {"type": 5, "params": {"url": "data:text/plain,hello"}},
    ]}
    text = json.dumps(log)
    result = check(text, registry, sentinel="secret-x")
    hosts = {entry["host"]: entry["class"] for entry in result["hosts"]}
    assert hosts == {"127.0.0.1": "local", "redirector.gvt1.com": "security",
                     "suggestqueries.google.com": "forbidden", "unknown.example": "unknown"}, hosts
    assert result["sentinel_hits"] == 1
    assert len(result["failures"]) == 3, result["failures"]
    # A failing host names the component that asked for it (annotation hash
    # joined by source id), never its path.
    tagged = {"constants": {"logSourceType": {"URL_REQUEST": 1}}, "events": [
        {"type": 1, "source": {"id": 7, "type": 1}, "params": {"traffic_annotation": 12345}},
        {"type": 2, "source": {"id": 7, "type": 1}, "params": {"url": "https://suggestqueries.google.com/x?q=1"}},
    ]}
    entry = check(json.dumps(tagged), registry)["hosts"][0]
    assert (entry["annotations"], entry["sources"]) == ([12345], ["URL_REQUEST"]), entry
    assert "/x" not in json.dumps(entry)
    # A log cut off mid-write (the browser quit) is still read.
    cut = text[: text.rfind('{"type": 5')]
    assert len(load_netlog(cut)["events"]) == 4
    assert host_of("[::1]:443") == "[::1]" and host_of("a.b") == "a.b" and host_of("not an origin") is None
    # The report never carries a path or query.
    assert "SECRET" not in json.dumps({k: v for k, v in result.items()})
    print("privacy_netlog self-test: ok")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--netlog")
    parser.add_argument("--registry")
    parser.add_argument("--sentinel")
    parser.add_argument("--consented", default="", help="comma-separated rule ids the run turned on (optional or speculative)")
    parser.add_argument("--report")
    parser.add_argument("--report-only", action="store_true", help="print the inventory, never fail")
    parser.add_argument("--validate", action="store_true", help="only validate the registry")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        return self_test()
    if not args.registry:
        parser.error("--registry is required")
    with open(args.registry, encoding="utf-8") as handle:
        registry = json.load(handle)
    problems = validate_registry(registry)
    if problems:
        for problem in problems:
            print(f"registry: {problem}", file=sys.stderr)
        return 1
    if args.validate:
        print(f"egress registry: {len(registry.get('rules', []))} rules, valid")
        return 0
    with open(args.netlog, encoding="utf-8", errors="replace") as handle:
        result = check(handle.read(), registry, args.sentinel,
                       consented=[rule for rule in args.consented.split(",") if rule])
    if args.report:
        with open(args.report, "w", encoding="utf-8") as handle:
            json.dump(result, handle, indent=2)
    for entry in result["hosts"]:
        print(f"  {entry['class']:<11} {entry['host']:<45} {entry['events']:>5}  {entry['rule'] or '-'}")
        if "annotations" in entry:
            print(f"              asked by: annotations {entry['annotations'] or '-'} · sources {entry['sources'] or '-'}")
    print(f"  sentinel hits: {result['sentinel_hits']}  events: {result['events']}")
    for failure in result["failures"]:
        print(f"FAIL {failure}")
    if args.report_only:
        return 0
    return 1 if result["failures"] else 0


if __name__ == "__main__":
    sys.exit(main())
