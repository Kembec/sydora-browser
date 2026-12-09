#!/usr/bin/env python3
"""Turns resource-bench.sh runs into perf-compare.py samples.
  python3 sydora/dev/resource-bench-jsonl.py RUN_DIR... > samples.jsonl
Each RUN_DIR (App/build/bench/<label>-<scenario>-<time>) gives one sample
per metric: memory and processes at the end of the idle phase (settle) and
of the run (done), idle CPU, and the p95 latencies the app reported.
Metric names carry the scenario, so runs of several scenarios can share a
file. Standard library only.
"""
import json
import os
import re
import sys

PHASE_COLUMNS = {"total_mb": "mb", "renderer_procs": "renderers"}
LATENCIES = {
    ("switch-space", "ui_ms"): "switch_space_ui_p95_ms",
    ("switch-space", "interactive_ms"): "switch_space_interactive_p95_ms",
    ("restore-hibernated", "content_ms"): "restore_hibernated_p95_ms",
    ("open-new-tab", "content_ms"): "open_tab_p95_ms",
    ("switch-recent-tab", "content_ms"): "switch_recent_tab_p95_ms",
}


def scenario(run):
    meta = os.path.join(run, "meta.txt")
    with open(meta, encoding="utf-8") as handle:
        match = re.search(r"scenario=(\S+)", handle.read())
    if not match:
        raise SystemExit(f"{meta}: no scenario")
    return match.group(1).replace(":", "_")


def samples(run):
    name = scenario(run)
    with open(os.path.join(run, "results.tsv"), encoding="utf-8") as handle:
        rows = [line.rstrip("\n").split("\t") for line in handle]
    header, phases = rows[0], {row[0]: row for row in rows[1:] if row}
    for phase in ("settle", "done"):
        row = phases.get(phase)
        if not row:
            continue
        for column, short in PHASE_COLUMNS.items():
            yield f"{name}.{phase}_{short}", float(row[header.index(column)])
    if "settle" in phases:
        yield f"{name}.settle_cpu_pct", float(phases["settle"][header.index("cpu_pct")])
    with open(os.path.join(run, "bench.log"), encoding="utf-8") as handle:
        for line in handle:
            match = re.search(r"result=(\S+) (\S+) n=\d+ .*p95=([\d.]+)", line)
            if match and (match.group(1), match.group(2)) in LATENCIES:
                yield f"{name}.{LATENCIES[(match.group(1), match.group(2))]}", float(match.group(3))


def main(argv):
    if not argv:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    for run in argv:
        for metric, value in samples(run):
            print(json.dumps({"metric": metric, "value": value, "better": "lower"}))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
