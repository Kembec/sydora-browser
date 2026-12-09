"""Prints a ux-bench.json report (sydora/dev/ux-bench.sh) as a table, or two
side by side: python3 ux-bench-summary.py report.json [after.json]."""
import json
import sys

ACTIONS = [
    ("library_first_render", "First sidebar render"),
    ("switch_resident", "Resident tab switch"),
    ("switch_rapid_abc", "Rapid A→B→C"),
    ("switch_space", "Space switch"),
    ("folder_toggle", "Folder open/close"),
    ("open_new_page", "New page (data:)"),
    ("wake_sleeping_tab", "Wake sleeping tab"),
]


def pick(entry, key, q):
    value = entry.get(key)
    if isinstance(value, dict):
        return value.get(q)
    return value if q == "p50" else None


def bodies(entry):
    b = entry.get("bodies_per_action") or entry.get("bodies") or {}
    return sum(b.values())


def fmt(x, digits=1):
    return "—" if x is None else f"{x:.{digits}f}"


def rows(report):
    out = {}
    for run in report["runs"]:
        n = run["registered_tabs"]
        for key, label in ACTIONS:
            e = run.get(key)
            if not e:
                continue
            out[(n, label)] = (
                pick(e, "visual_ms", "p50"), pick(e, "visual_ms", "p95"), pick(e, "visual_ms", "max"),
                pick(e, "sync_ms", "p95"), bodies(e), pick(e, "interactive_ms", "p95"),
            )
        for i, frames in enumerate(run.get("swipe_animation_frames", [])):
            iv = frames.get("interval_ms", {})
            out[(n, f"Swipe spring {i + 1}: frames/hitches")] = (
                iv.get("p50"), iv.get("p95"), iv.get("max"), None,
                sum(frames.get("bodies", {}).values()), None, frames.get("frames"), frames.get("hitches"))
        idle = run.get("idle_5s", {})
        out[(n, "Idle 5 s: CPU % / wake-ups/s")] = (idle.get("cpu_percent_total"), idle.get("wakeups_per_s"),
                                                    idle.get("cpu_ms_main"), None, None, None)
        snap = run.get("snapshot_capture_ms", {})
        out[(n, "Tab picture capture")] = (snap.get("p50"), snap.get("p95"), snap.get("max"), None, None, None)
    return out


def main():
    reports = [json.load(open(path)) for path in sys.argv[1:3]]
    for r, path in zip(reports, sys.argv[1:3]):
        env = r["environment"]
        print(f"{path}: {env['model']} · {env['cpu']} · {env['memory_gb']:.0f} GB · {env['display_max_fps']} Hz · "
              f"{env['build_config']} · commit {env['commit']} · load {', '.join(f'{x:.1f}' for x in env['load_average'])}")
    tables = [rows(r) for r in reports]
    keys = list(tables[0].keys())
    head = "| Tabs | Action | visual p50 | p95 | max | sync p95 | bodies | interactive p95 |"
    if len(tables) == 2:
        head = "| Tabs | Action | p50 before → after | p95 before → after | max before → after | bodies before → after |"
    print(head)
    print("|" + "---|" * (head.count("|") - 1))
    for key in keys:
        n, label = key
        a = tables[0][key]
        if len(tables) == 2:
            b = tables[1].get(key, (None,) * 6)
            print(f"| {n} | {label} | {fmt(a[0])} → {fmt(b[0])} | {fmt(a[1])} → {fmt(b[1])} | "
                  f"{fmt(a[2])} → {fmt(b[2])} | {fmt(a[4], 0)} → {fmt(b[4], 0)} |")
        else:
            extra = f" ({a[6]} frames, {a[7]} hitches)" if len(a) > 6 else ""
            print(f"| {n} | {label}{extra} | {fmt(a[0])} | {fmt(a[1])} | {fmt(a[2])} | {fmt(a[3])} | "
                  f"{fmt(a[4], 0)} | {fmt(a[5])} |")


main()
