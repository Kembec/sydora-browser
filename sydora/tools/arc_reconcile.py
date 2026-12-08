#!/usr/bin/env python3 -I
"""Arc -> Sydora reconciliation report (local only, read-only).

Compares what Arc holds with what Sydora holds after an import, per profile
and per category, and says what came over, what did not, and why. It reads
both sides read-only (SQLite opened with mode=ro on a temporary copy) and
writes the report next to the Arc backups; it prints only counts.

    arc_reconcile.py [--arc DIR] [--sydora DIR] [--out FILE]

--arc     Arc's folder or a backup copy of it (default: newest backup in
          ~/Backups/Arc, else ~/Library/Application Support/Arc)
--sydora  Sydora's data folder (default ~/Library/Application Support/Sydora)
"""
import argparse, datetime, glob, json, os, shutil, sqlite3, sys, tempfile

HOME = os.path.expanduser("~")
SYSTEM_PROFILE = "__ARC_SYSTEM_PROFILE"
NOT_MIGRATABLE = {
    "Easels / Notes": "content lives on Arc's servers (StorableARCDocuments is empty locally)",
    "Passkeys / trusted vault": "bound to the device and to the Arc/Google account; re-register them",
    "Arc account & sync": "Arc's Firebase/CloudKit identity; no meaning outside Arc",
    "Sessions_Encrypted": "Arc's encrypted window sessions; Sydora restores its own tabs instead",
    "Boosts": "none present in this Arc install",
    "Link rules (URL contains ...)": "Arc's rule format does not map to Sydora's host/path rules; default destination is mapped",
}


def default_arc():
    backups = sorted(glob.glob(os.path.join(HOME, "Backups/Arc/arc-*/Arc")))
    return backups[-1] if backups else os.path.join(HOME, "Library/Application Support/Arc")


def query(db_path, sql):
    """Runs |sql| on a private copy of |db_path| (never touches the original)."""
    if not os.path.isfile(db_path) or os.path.getsize(db_path) == 0:
        return None
    tmp = tempfile.mkdtemp()
    try:
        copy = os.path.join(tmp, "db")
        shutil.copy2(db_path, copy)
        for suffix in ("-wal", "-journal"):
            if os.path.exists(db_path + suffix):
                shutil.copy2(db_path + suffix, copy + suffix)
        con = sqlite3.connect(f"file:{copy}?mode=ro", uri=True)
        try:
            return con.execute(sql).fetchone()[0]
        except sqlite3.Error:
            return None
        finally:
            con.close()
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def du(path):
    total = 0
    for root, _, files in os.walk(path):
        for f in files:
            try:
                total += os.path.getsize(os.path.join(root, f))
            except OSError:
                pass
    return total


def count_entries(path):
    return len([e for e in os.listdir(path) if not e.startswith(".")]) if os.path.isdir(path) else 0


def profile_stats(d):
    """Counts for one Chromium profile directory |d|."""
    cookies = os.path.join(d, "Network/Cookies")
    if not os.path.exists(cookies):
        cookies = os.path.join(d, "Cookies")
    ext = os.path.join(d, "Extensions")
    return {
        "cookies": query(cookies, "select count(*) from cookies"),
        "cookies_with_value": query(cookies, "select count(*) from cookies where length(encrypted_value) > 0 or length(value) > 0"),
        "cookie_sites": query(cookies, "select count(distinct host_key) from cookies"),
        "logins": query(os.path.join(d, "Login Data"), "select count(*) from logins"),
        "history_urls": query(os.path.join(d, "History"), "select count(*) from urls"),
        "history_visits": query(os.path.join(d, "History"), "select count(*) from visits"),
        "autofill": query(os.path.join(d, "Web Data"), "select count(*) from autofill"),
        "extensions": len([e for e in os.listdir(ext) if e != "Temp" and not e.startswith(".")]) if os.path.isdir(ext) else 0,
        "extension_settings": count_entries(os.path.join(d, "Local Extension Settings")),
        "indexeddb_origins": count_entries(os.path.join(d, "IndexedDB")),
        "local_storage_bytes": du(os.path.join(d, "Local Storage")),
        "service_worker_bytes": du(os.path.join(d, "Service Worker")),
    }


def cookie_hosts(d):
    path = os.path.join(d, "Network/Cookies")
    if not os.path.isfile(path):
        path = os.path.join(d, "Cookies")
    if not os.path.isfile(path):
        return None
    tmp = tempfile.mkdtemp()
    try:
        copy = os.path.join(tmp, "db")
        shutil.copy2(path, copy)
        if os.path.exists(path + "-wal"):
            shutil.copy2(path + "-wal", copy + "-wal")
        con = sqlite3.connect(f"file:{copy}?mode=ro", uri=True)
        try:
            return {r[0] for r in con.execute("select distinct host_key from cookies")}
        finally:
            con.close()
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def isolation(arc_ud, sydora, pairs):
    """Per imported profile: sites whose cookies exist only in ANOTHER Arc
    profile but turned up in this Sydora profile (contamination), and sites
    of this Arc profile missing in Sydora. Counts only."""
    rows = []
    src = {a: cookie_hosts(os.path.join(arc_ud, a)) or set() for a, _ in pairs}
    for a, t in pairs:
        dst = cookie_hosts(os.path.join(sydora, "Chromium", t))
        if dst is None:
            rows.append((a, t, None, None))
            continue
        others = set().union(*[h for b, h in src.items() if b != a]) - src[a]
        rows.append((a, t, len(dst & others), len(src[a] - dst)))
    return rows


def arc_sidebar(arc):
    data = json.load(open(os.path.join(arc, "StorableSidebar.json")))
    main = next(c for c in data["sidebar"]["containers"] if "items" in c)
    items = {x["id"]: x for x in main["items"] if isinstance(x, dict)}

    def walk(cid):
        tabs = folders = splits = 0
        for child in items.get(cid, {}).get("childrenIds", []):
            it = items.get(child)
            if not it:
                continue
            kind = next(iter(it["data"]))
            if kind == "tab":
                tabs += 1
            elif kind in ("list", "splitView"):
                if kind == "list":
                    folders += 1
                else:
                    splits += 1
                t, f, s = walk(child)
                tabs, folders, splits = tabs + t, folders + f, splits + s
        return tabs, folders, splits

    spaces = []
    for s in (x for x in main["spaces"] if isinstance(x, dict)):
        ids = s.get("newContainerIDs") or s["containerIDs"]
        pairs = {}
        for i in range(0, len(ids) - 1, 2):
            key = ids[i] if isinstance(ids[i], str) else next(iter(ids[i]))
            pairs[key] = ids[i + 1]
        prof = s.get("profile", {})
        profile = "Default" if prof.get("default") else prof.get("custom", {}).get("_0", {}).get("directoryBasename", "?")
        pt, pf, ps = walk(pairs.get("pinned"))
        ut, _, _ = walk(pairs.get("unpinned"))
        spaces.append({"id": s["id"], "name": s.get("title") or "", "profile": profile,
                       "pinned_tabs": pt, "folders": pf, "splits": ps, "today_tabs": ut})
    favorites = {}
    tops = main.get("topAppsContainerIDs", [])
    for i in range(0, len(tops) - 1, 2):
        key = tops[i]
        prof = "Default" if "default" in key else key.get("custom", {}).get("_0", {}).get("directoryBasename", "?")
        favorites[prof] = walk(tops[i + 1])[0]
    return spaces, favorites


def sydora_library(sydora):
    lib = json.load(open(os.path.join(sydora, "Library.json")))

    def walk(items):
        tabs = folders = splits = 0
        for it in items or []:
            kind = it.get("kind")
            if kind in ("folder", "split") or it.get("children"):
                if kind == "split" or it.get("splitFractions"):
                    splits += 1
                else:
                    folders += 1
                t, f, s = walk(it.get("children"))
                tabs, folders, splits = tabs + t, folders + f, splits + s
            else:
                tabs += 1
        return tabs, folders, splits

    spaces = {}
    for s in lib["spaces"]:
        pt, pf, ps = walk(s.get("pinned"))
        spaces[s["id"].upper()] = {"name": s["name"], "profile": s["profileID"], "pinned_tabs": pt,
                                   "folders": pf, "splits": ps, "today_tabs": walk(s.get("today"))[0],
                                   "order": len(spaces)}
    favorites = {p["id"]: walk(p.get("favorites"))[0] for p in lib["profiles"]}
    names = {p["id"]: p["name"] for p in lib["profiles"]}
    mapping = (lib.get("settings") or {}).get("arcProfiles") or {}
    return spaces, favorites, names, mapping, len(lib.get("archive") or [])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--arc", default=default_arc())
    ap.add_argument("--sydora", default=os.path.join(HOME, "Library/Application Support/Sydora"))
    ap.add_argument("--out", default=os.path.join(HOME, "Backups/Arc",
                    "reconciliation-" + datetime.datetime.now().strftime("%Y%m%d-%H%M%S") + ".md"))
    a = ap.parse_args()
    arc_ud = os.path.join(a.arc, "User Data")
    local_state = json.load(open(os.path.join(arc_ud, "Local State")))
    arc_names = {k: v.get("name", k) for k, v in local_state.get("profile", {}).get("info_cache", {}).items()}

    arc_spaces, arc_favs = arc_sidebar(a.arc)
    sy_spaces, sy_favs, sy_names, mapping, sy_archive = sydora_library(a.sydora)
    # Arc profile dir -> Sydora profile dir
    to_sydora = {("Default" if k == "default" else k): v for k, v in mapping.items()}

    lines = [f"# Arc → Sydora reconciliation — {datetime.datetime.now():%Y-%m-%d %H:%M}", "",
             f"- Arc source: `{a.arc}`", f"- Sydora data: `{a.sydora}`", "",
             "## Spaces (order, profile, contents)", "",
             "| # | Space | Arc profile → Sydora profile | Pinned tabs | Folders | Splits | Today tabs | Result |",
             "|---|---|---|---|---|---|---|---|"]
    problems = 0
    for i, s in enumerate(arc_spaces):
        d = sy_spaces.get(s["id"].upper())
        if not d:
            lines.append(f"| {i+1} | {s['name']} | {s['profile']} → — | {s['pinned_tabs']} | {s['folders']} | {s['splits']} | {s['today_tabs']} | **missing** |")
            problems += 1
            continue
        ok_prof = to_sydora.get(s["profile"], d["profile"]) == d["profile"]
        same = all(s[k] == d[k] for k in ("pinned_tabs", "folders", "splits")) and ok_prof and d["order"] == i
        problems += 0 if same else 1
        cell = lambda k: f"{s[k]}" if s[k] == d[k] else f"{s[k]} → {d[k]}"
        lines.append(f"| {i+1} | {s['name']} | {arc_names.get(s['profile'], s['profile'])} ({s['profile']}) → "
                     f"{sy_names.get(d['profile'], d['profile'])} ({d['profile']}) | {cell('pinned_tabs')} | {cell('folders')} | "
                     f"{cell('splits')} | {cell('today_tabs')} | {'OK' if same else 'DIFFERS'} |")
    lines += ["", "Today tabs: Arc's unpinned tabs come over as today tabs; Sydora may add or close some after use.", "",
              "## Favorites", "", "| Arc profile | Arc | Sydora | Note |", "|---|---|---|---|"]
    used = {s["profile"] for s in arc_spaces}
    for prof, n in arc_favs.items():
        if prof not in used:
            lines.append(f"| {prof} | {n} | — | profile of another Mac with no space here: skipped on purpose |")
            continue
        tgt = to_sydora.get(prof)
        got = sy_favs.get(tgt)
        lines.append(f"| {arc_names.get(prof, prof)} ({prof}) | {n} | {got if got is not None else '—'} | {'OK' if got == n else 'DIFFERS'} |")
        problems += 0 if got == n else 1

    lines += ["", "## Browser data per profile", ""]
    cats = ["cookies", "cookies_with_value", "cookie_sites", "logins", "history_urls", "history_visits", "autofill",
            "extensions", "extension_settings", "indexeddb_origins", "local_storage_bytes", "service_worker_bytes"]
    for prof in sorted({s["profile"] for s in arc_spaces}):
        if arc_names.get(prof) == SYSTEM_PROFILE:
            continue
        tgt = to_sydora.get(prof)
        src = profile_stats(os.path.join(arc_ud, prof))
        dst = profile_stats(os.path.join(a.sydora, "Chromium", tgt)) if tgt else {}
        lines += [f"### {arc_names.get(prof, prof)}: Arc `{prof}` → Sydora `{tgt or '—'}`", "",
                  "| Category | Arc | Sydora | Note |", "|---|---|---|---|"]
        for c in cats:
            av, sv = src.get(c), dst.get(c)
            note = ""
            if c == "autofill" and av is None:
                note = "Arc's Web Data could not be read (locked or damaged copy)"
            elif c == "cookies_with_value" and av and sv is not None and sv < av:
                note = f"{av - sv} cookies could not be decrypted (blanked): those sites need a new sign-in"
            elif c.endswith("_bytes"):
                note = "size on disk; compacted on first launch, so equal is not expected"
            elif av is not None and sv is not None and sv != av:
                note = "differs: Sydora may have added data since the import" if sv > av else "fewer than in Arc"
            lines.append(f"| {c} | {av if av is not None else 'n/a'} | {sv if sv is not None else 'n/a'} | {note} |")
        lines.append("")
    pairs = [(p, to_sydora[p]) for p in sorted({s["profile"] for s in arc_spaces}) if to_sydora.get(p)]
    lines += ["## Profile isolation (cookies by site)", "",
              "| Arc → Sydora | Sites only in another profile found here | Sites of this profile missing |",
              "|---|---|---|"]
    for a_, t, leaked, missing in isolation(arc_ud, a.sydora, pairs):
        lines.append(f"| {a_} → {t} | {'n/a' if leaked is None else leaked} | {'n/a' if missing is None else missing} |")
        problems += 1 if leaked else 0
    lines += ["", "Expected: 0 in the middle column. Sites visited in Sydora after the import also count",
              "there if they were only known to the other profile before.", ""]
    archive = json.load(open(os.path.join(a.arc, "StorableArchiveItems.json")))
    arc_arch = len([x for x in archive.get("items", []) if isinstance(x, dict)])
    lines += ["## Archived tabs", "", f"Arc: {arc_arch} entries; Sydora: {sy_archive} (Sydora keeps the newest 500).", "",
              "## Not migrated, and why", ""] + [f"- **{k}**: {v}" for k, v in NOT_MIGRATABLE.items()] + [
              "", "## Sessions", "",
              "Cookies imported ≠ signed in. Signed-in state per site is checked by hand,",
              "with Sydora running (sydora/docs/MIGRATION.md, section Verify sessions).", ""]
    os.makedirs(os.path.dirname(a.out), exist_ok=True)
    with open(os.open(a.out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        f.write("\n".join(lines))
    print(f"report: {a.out}")
    print(f"spaces: Arc {len(arc_spaces)}, Sydora {len(sy_spaces)}; structural differences: {problems}")
    return 0 if problems == 0 else 2


if __name__ == "__main__":
    sys.exit(main())
