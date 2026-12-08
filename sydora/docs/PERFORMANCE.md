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

## Library.json read once at launch (2026-12-08)

Before Chromium starts, `ProtectedContent.prepare` (Widevine) and
`ProtectedVideo.wasOnAtLaunch` (FairPlay in Chromium) each read the whole
`Library.json` and parsed it with `JSONSerialization` for one boolean;
`Library.load()` then read and decoded it a third time. Now
`Model/LaunchLibrary.swift` decodes it once, both readers take their
setting from that decode, and `Library.load()` takes the decoded library
(only while the file is unchanged on disk; the copy is dropped once taken).

Measured: the work removed from every launch (2 reads + 2 parses), on
synthetic libraries built from the import self-test's library (tabs with
docs-like URLs, folders), median of 50 runs, warm cache, Apple silicon,
`swiftc -O`:

| Tabs in the library | File | Removed per launch (median / p95) |
|---|---|---|
| 50 | 18 KB | 0.47 / 0.69 ms |
| 200 | 64 KB | 0.72 / 1.03 ms |
| 1,000 | 306 KB | 2.93 / 3.10 ms |
| 3,000 | 917 KB | 8.47 / 14.99 ms |

Small, and proportional to the library; it also avoids building two
throw-away object graphs of the whole file before the first window. One
behaviour is now consistent: a `Library.json` that does not decode (or has
no spaces) starts a new library with default settings, and Widevine and
FairPlay now follow those defaults instead of the unreadable file.

## Self-test after these changes

`--selftest`: 347 checks passed, 2 failed (Peek, needs an idle Mac; also
fails on upstream). `--import-test`: 34 passed, 0 failed.

## App icons from the bundle (Kinetic, 2026-12-08)

The Dock icons were drawn at run time from SVG strings; the Kinetic themes
are `.icns` files built by `scripts/make-icons.sh` and loaded once each.
"Space color" draws the Kinetic tile in the space's hue under a pre-rendered
mark layer, only when a new color shows up, and keeps the last four.
No timer, no new process: "Every day" still looks again when the app comes
to the front, and the Dock plug-in at midnight.

Same Mac, same ad hoc test identity, fresh data folder, three alternating
runs each, a busy machine (load 8–15 from other builds):

| | before (`main`) | after |
|---|---|---|
| Launch to DevTools endpoint | 1.23–1.38 s | 0.96–1.29 s |
| Memory, app + helpers, 30 s after launch | 211–332 MB | 214–333 MB |
| CPU at idle, 30 s window | ≈0 % | ≈0 % |
| Choosing all 8 icons (self-test, `info app icon`) | — | 0.48 s |
| App bundle | 387 048 KB | +976 KB (themes 853 KB, AppIcon.icns +62 KB, its copy in the FairPlay helper +62 KB) |

Launch and memory differ by less than the run-to-run noise.

## Open items, by expected impact

1. The Swift layer ships unoptimised because of the Swift 6.2 crash
   ([KNOWN-ISSUES](KNOWN-ISSUES.md)): find the root cause or wait for a
   newer Xcode.
2. History queries still run on the main thread (now ~10–20 ms): move them
   to a background connection with cancellation.
3. ~~Library.json is decoded three times before Chromium starts~~: once
   since 2026-12-08 (above).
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
