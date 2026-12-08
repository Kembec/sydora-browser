# Performance

What Sydora changes over OpenArch to stay fast in long sessions, with how
each change was measured. Add to this file with every `perf:` commit.

## Measured on 2026-12-08

Reference data: a real command-bar history index after an Arc import,
72,798 pages, 25 MB of URL and title text (average URL 307 characters,
mostly old tracking links). Timings with `/usr/bin/sqlite3` 3.51 (the
library the app links) on a copy, warm cache, Apple silicon.

| Change | Before | After |
|---|---|---|
| **History index pruned at launch**: pages visited once and not for 90 days are dropped from the command bar's index (Chromium's own history keeps them; Chrome's omnibox ignores them too). 72,798 → 35,486 rows. | search 195 ms, inline completion 69 ms | search 19 ms, inline completion 10 ms |
| **No `lower()` per row** in history searches (`LIKE` is already ASCII case-insensitive, as `lower()` is) | | ~30 % of the remaining scan |
| **Search results cached** per query until the next write: the command bar no longer runs the same search again when the search engine's suggestions arrive | 2 searches per keystroke | 1 |
| **History writes**: `PRAGMA synchronous = NORMAL` with WAL | fsync per visit and title change | fsync at checkpoints (safe with WAL) |

The command bar did 2–3 of these queries on the main thread per keystroke:
roughly 0.4–0.6 s of blocked UI per key before, ~30 ms after.

Considered and rejected: an FTS5 trigram index. Queries drop to 3–5 ms, but
building it took 15.7 s and the file grew from 30 MB to 162 MB.

## Not measured in isolation (main-thread work removed)

| Change | Why |
|---|---|
| **Library.json saved in the background**: the throttled save (now at most every 2 s, was 1 s) encodes and writes on a serial queue; saves at quit, import and backup stay synchronous and wait for it. No more pretty-printing. | A page whose title counts up (unread mail, timers) caused a ~215 KB JSON encode and atomic write on the main thread every second. |
| **Favicons**: PNG encoding and writing moved off the main thread, identical files not rewritten, disk misses remembered, and only a host's *first* icon invalidates views. | Every favicon change (badges, counters) used to re-render the whole sidebar and command bar and convert TIFF→PNG on the main thread. |
| **Memory pressure**: on macOS's warning, background tabs idle for 15 min go to sleep (if tab sleeping is on); on critical, every background tab idle for 1 min. | OpenArch only slept tabs on a 60 s timer after Settings' delay (default 120 min). |
| Download spinner limited to 30 fps. | `TimelineView(.animation)` ran at the display's full rate. |

## Self-test after these changes

`--selftest`: 347 checks passed, 2 failed (Peek, needs an idle Mac; also
fails on upstream). `--import-test`: 34 passed, 0 failed.

## Open items, by expected impact

1. The Swift layer ships unoptimised because of the Swift 6.2 crash
   ([KNOWN-ISSUES](KNOWN-ISSUES.md)): find the root cause or wait for a
   newer Xcode.
2. History queries still run on the main thread (now ~10–20 ms): move them
   to a background connection with cancellation.
3. Library.json is decoded three times before Chromium starts
   (`ProtectedMedia.swift`, `ProtectedVideo.swift`, `Library.load`).
4. Built-in content scripts run in every frame (`media.js` in an isolated
   world, `protected-content.js` in all frames).
5. `scripts/memory-bench.sh` measures with background throttling off; add
   an everyday mode.

## How to measure

- Command bar: copy the index (`sqlite3 "file:…/History.sqlite?mode=ro"
  ".backup /tmp/h.sqlite"`) and time the queries in `Model/History.swift`
  with `.timer on`. Never measure on the live file.
- Memory: `scripts/memory-bench.sh` (see its header).
- Main thread: Instruments › Time Profiler on a `sydora/dev/run.sh` build.
