#!/usr/bin/env python3
"""Checks sydora/perf/budgets.json, the integration contract of
sydora/docs/PERFORMANCE-CONSTITUTION.md.

  python3 sydora/tools/perf_budgets.py [path/to/budgets.json]

Fails (exit 1) when an integration lacks a contract key, names a metric the
manifest does not define, gives a budget without target/unit/status/evidence,
calls a budget "measured" without a value, or lists a source file that does
not exist. Prints a summary otherwise. Standard library only.
"""
import json
import os
import sys

REQUIRED = [
    "id", "sources", "lifecycle", "resources", "initializes", "starts_work", "stops_work",
    "memory", "disk", "cancellation", "pressure", "shared_infrastructure",
    "essential_under_degradation", "measurement", "budgets",
]
STATES = {"dormant", "cached", "background", "active", "busy"}
STATUSES = {"hypothesis", "measured", "exceeded"}


def check(manifest, root):
    errors = []
    metrics = manifest.get("metrics", {})
    if not isinstance(metrics, dict) or not metrics:
        errors.append("manifest: 'metrics' must define at least one metric")
    seen = set()
    for index, entry in enumerate(manifest.get("integrations", [])):
        name = entry.get("id", f"#{index}")
        for key in REQUIRED:
            value = entry.get(key)
            if value in (None, "", [], {}):
                errors.append(f"{name}: missing '{key}'")
        if name in seen:
            errors.append(f"{name}: duplicate id")
        seen.add(name)
        for state in entry.get("lifecycle", []):
            if state not in STATES:
                errors.append(f"{name}: unknown lifecycle state '{state}'")
        for source in entry.get("sources", []):
            if not os.path.exists(os.path.join(root, source)):
                errors.append(f"{name}: source '{source}' does not exist")
        for metric, budget in (entry.get("budgets") or {}).items():
            where = f"{name}.{metric}"
            if metric not in metrics:
                errors.append(f"{where}: metric not defined in 'metrics'")
            for key in ("target", "unit", "status", "evidence"):
                if key not in budget or budget[key] in ("", None):
                    errors.append(f"{where}: missing '{key}'")
            status = budget.get("status")
            if status not in STATUSES:
                errors.append(f"{where}: status must be one of {sorted(STATUSES)}")
            if status in ("measured", "exceeded") and not isinstance(budget.get("value"), (int, float)):
                errors.append(f"{where}: a {status} budget needs a numeric 'value'")
            if status == "measured" and isinstance(budget.get("value"), (int, float)) \
                    and isinstance(budget.get("target"), (int, float)) and budget["value"] > budget["target"]:
                errors.append(f"{where}: value {budget['value']} exceeds target {budget['target']}: "
                              "mark it 'exceeded' with the reason, never raise the target silently")
    if not manifest.get("integrations"):
        errors.append("manifest: no integrations")
    return errors


def main():
    root = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
    path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(root, "sydora", "perf", "budgets.json")
    try:
        with open(path, encoding="utf-8") as handle:
            manifest = json.load(handle)
    except (OSError, ValueError) as error:
        print(f"perf budgets: cannot read {path}: {error}")
        return 1
    errors = check(manifest, root)
    for error in errors:
        print(f"FAIL {error}")
    if errors:
        return 1
    budgets = [b for i in manifest["integrations"] for b in i["budgets"].values()]
    measured = sum(1 for b in budgets if b["status"] == "measured")
    exceeded = sum(1 for b in budgets if b["status"] == "exceeded")
    print(f"perf budgets: {len(manifest['integrations'])} integrations, {len(budgets)} budgets "
          f"({measured} measured, {len(budgets) - measured - exceeded} hypotheses, {exceeded} exceeded): ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
