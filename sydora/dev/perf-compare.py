#!/usr/bin/env python3
"""Compares two benchmark runs from the same reference Mac (regression gate,
sydora/docs/PERFORMANCE-CONSTITUTION.md#regression-gate).

  python3 sydora/dev/perf-compare.py base.jsonl candidate.jsonl [--threshold 5]

Each file has one JSON object per line: {"metric": name, "value": number}
and optionally "better": "lower" (default) or "higher". Several lines per
metric are samples. A metric REGRESSES when the candidate's median is worse
than the base's by more than the threshold (percent) AND by more than the
spread of the base samples (max - min); within the spread it is NOISE.
Exit 1 when any metric regresses or a base metric is missing. Standard
library only.
"""
import json
import statistics
import sys


def load(path):
    samples, better = {}, {}
    with open(path, encoding="utf-8") as handle:
        for number, line in enumerate(handle, 1):
            line = line.strip()
            if not line:
                continue
            try:
                row = json.loads(line)
                name, value = row["metric"], float(row["value"])
            except (ValueError, KeyError, TypeError) as error:
                raise SystemExit(f"{path}:{number}: not a metric line ({error})")
            samples.setdefault(name, []).append(value)
            better[name] = row.get("better", "lower")
    return samples, better


def compare(base, candidate, better, threshold):
    rows, failed = [], False
    for name in sorted(base):
        if name not in candidate:
            rows.append((name, "MISSING", "", "", ""))
            failed = True
            continue
        b, c = statistics.median(base[name]), statistics.median(candidate[name])
        spread = max(base[name]) - min(base[name])
        worse = (c - b) if better.get(name, "lower") == "lower" else (b - c)
        percent = (worse / abs(b) * 100) if b else (100.0 if worse > 0 else 0.0)
        if worse > 0 and percent > threshold and worse > spread:
            verdict, failed = "REGRESSION", True
        elif worse < 0 and -percent > threshold and -worse > spread:
            verdict = "IMPROVED"
        else:
            verdict = "NOISE" if abs(worse) > 0 else "SAME"
        rows.append((name, verdict, f"{b:.4g}", f"{c:.4g}", f"{percent:+.1f}% worse (spread {spread:.3g}, n={len(base[name])}/{len(candidate[name])})"))
    return rows, failed


def main(argv):
    args = [a for a in argv if not a.startswith("--")]
    threshold = 5.0
    if "--threshold" in argv:
        threshold = float(argv[argv.index("--threshold") + 1])
        args.remove(argv[argv.index("--threshold") + 1])
    if len(args) != 2:
        print(__doc__)
        return 2
    base, better = load(args[0])
    candidate, better_c = load(args[1])
    better.update({k: v for k, v in better_c.items() if k not in better})
    rows, failed = compare(base, candidate, better, threshold)
    for row in rows:
        print("\t".join(row))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
