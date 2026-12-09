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

## Live Folders under the performance constitution (2026-12-08)

Rules: [PERFORMANCE-CONSTITUTION.md](PERFORMANCE-CONSTITUTION.md); design:
[LIVE-FOLDERS.md](LIVE-FOLDERS.md). Before = the loop at `e4b8ee7` (a
global 5-min timer over every live folder of every space, all at once, two
requests per pull request per folder). After = `LiveFolderService` with the
integration lifecycle.

**Requests** — `swift run -c release --package-path sydora/integrations
LiveFoldersBench`: a synthetic model with the same fake provider for both
(2 profiles, 20 spaces, 100 live folders, 6 distinct searches per profile,
8 pull requests per search out of 25, 30 ms per request). Counts are exact
for the model; wall times are of the model, not of github.com.

| Round | Before: requests (duplicates) / peak at once | After, all 20 spaces shown | After, 1 space shown (the usual case) |
|---|---:|---:|---:|
| cold | 1,700 (1,596) / 100 | 104 (0) / 4 | 45 (0) / 4 |
| +5 min, nothing changed | 1,700 (1,596) / 100 | 58 (0) / 4 | 25 (0) / 4 |
| network down | — | 4, then 0 while backing off | |

Hidden spaces send nothing until shown; the old loop refreshed all 20.
Wall time of a cold round with all spaces shown grows (578 → 865 ms in the
model) because at most 4 requests run at once instead of 100: a deliberate
trade, invisible with one space shown (414 ms).

**In the app** (`selftest.sh --livefolders-test`, fake github.com, 18 checks):
5 searches for the shown space's 5 folders, none for 19 hidden spaces; 100
folders filled by visiting every space with **52 requests** (39 coalesced,
899 cache hits), 0 duplicates, 0 requests crossing profiles, peak 2 (the app
was in the background during the test, so the background limit applied).

**Incremental memory** (`sydora/dev/livefolders-memory.sh 5`: the same 20
spaces × 5 folders × 4 tabs, live vs static, one process per sample,
alternating; M3 Pro 18 GB, macOS 26.6.2, Swift 6.2.3 debug configuration,
engine 158.0.8127.91, load 4–9 on 11 cores):

| | Samples (MB) | Median |
|---|---|---:|
| static folders | 64.31 61.99 59.28 59.75 59.35 | 59.75 |
| live folders | 66.33 66.83 67.88 66.77 67.27 | 66.83 |
| **incremental** | | **+7.1 MB** (static spread 5.0 MB) |

Within the 15 MB hypothesis for GitHub in the background. It includes the
check badges the live folders draw and the dynamically created items; the
service's own caches are below what a footprint can resolve for 100
folders (−0.02 to +0.03 MB across runs, LiveFoldersBench).

**Overhead of the mechanism**: 66–111 µs CPU per folder refresh served
from cache (LiveFoldersBench, 2,000 refreshes, 4 runs; the high end with
the Mac at load 10–12). With 5 folders shown
every 5 min that is under 0.5 ms of CPU per 5 minutes — an estimate from the
measured per-refresh cost, not a measured idle average.

Not measured: energy, wakeups (one coalesced timer per 5/15 min by
construction), a 24-h session.

## Privacy defaults and the privacy gate (2026-12-08)

[PRIVACY-CONSTITUTION.md](PRIVACY-CONSTITUTION.md). Debug build, Apple
silicon Mac under load from other builds (indicative, not a reference-Mac
benchmark), `--privacy-test` via `sydora/dev/privacy-gate.sh`, two runs
(clean install, restart):

| Measure | Value |
|---|---|
| Footprint of the first public fetch (creates the anonymous off-the-record context on engines without `fetchPublicURL`) | +0.3 MB / +1.9 MB (two runs) |
| First public fetch, local server | 12 ms / 5 ms |
| `QueryEgress` per keystroke, 202 local names (only with suggestions turned on) | ~97 µs |
| Timers added | 0 (one 30 s deadline per fetch, gone with the fetch) |
| Requests per keystroke with suggestions off (default) | 0 (was 1 to Google) |
| Requests at start removed | ListAccounts per profile without Google cookies, AI Mode eligibility |
| Extra renderers | 0 |

Integrations that are off cost nothing new: the anonymous context is made
on the first public fetch only, and the account check exists only as a
button.

## Open items, by expected impact

1. The Swift layer ships unoptimised because of the Swift 6.2 crash
   ([KNOWN-ISSUES](KNOWN-ISSUES.md)): the optimised build corrupts the
   heap (trap in Chromium's allocator, 2026-12-08); finding the first bad
   write needs an engine without the PartitionAlloc malloc shim, or a
   newer Xcode.
2. History queries still run on the main thread (now ~10–20 ms): move them
   to a background connection with cancellation.
3. ~~Library.json is decoded three times before Chromium starts~~: once
   since 2026-12-08 (above).
4. Built-in content scripts run in every frame (`media.js` in an isolated
   world, `protected-content.js` in all frames).
5. `scripts/memory-bench.sh` measures with background throttling off; add
   an everyday mode (in progress on the resource governor's branch, not
   on main yet). Integrations are measured with their own scripts, listed
   in `sydora/perf/budgets.json`.

## How to measure

- Command bar: copy the index (`sqlite3 "file:…/History.sqlite?mode=ro"
  ".backup /tmp/h.sqlite"`) and time the queries in `Model/History.swift`
  with `.timer on`. Never measure on the live file.
- Memory: `scripts/memory-bench.sh` (see its header).
- Main thread: Instruments › Time Profiler on a `sydora/dev/run.sh` build.
