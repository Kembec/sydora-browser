# Performance

What Sydora changed from the code it started from to stay fast in long sessions, with how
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
| **Memory pressure**: on macOS's warning, background tabs idle for 15 min go to sleep (if tab sleeping is on); on critical, every background tab idle for 1 min. With the resource governor on (the default) these two rules are kept as its age rule, and pressure also lowers its memory budget (30 % → 20 % → 10 % of RAM) and narrows background loads; see [RESOURCE-GOVERNOR.md](RESOURCE-GOVERNOR.md). With it off, exactly the rules above. | Before, tabs only slept on a 60 s timer after Settings' delay (default 120 min). |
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

## Experience: sidebar, transitions, motion (2026-12-08)

Measured with `sydora/dev/ux-bench.sh` (sydora/docs/EXPERIENCE.md):
synthetic libraries in the self-test's data folder, three resident pages
from `data:` URLs (no network), the rest registered but not loaded.
Apple M3 Pro, 18 GB, 120 Hz display, **debug** build both sides (Swift
6.2), load average 4–6, `nice 5`, alternating before/after runs. Before =
`origin/main` (a92f9b0; no `App/` change since e4b8ee7) with only the
bench added. Times end at the next display refresh after the action
(`visual`); at 120 Hz one frame is 8.3 ms, the floor.

| 1,000 registered tabs | Before p50 / p95 | After p50 / p95 | Sidebar bodies per action |
|---|---|---|---|
| Resident tab switch | 114.5 / 122.7 ms | **8.3 / 16.6 ms** | 952 → 2 |
| Rapid A → B → C | 134.6 ms | 11.1 ms | 952 → 2 |
| Space switch | 629 / 893 ms | **55 / 62 ms** | 1,473 → 46 |
| Folder open/close | 95.5 / 108 ms | 16.5 / 18.1 ms | 12 → 4 |
| New page, to first frame / loaded (p95) | 147 / 238 ms | 39 / 46 ms | 955 → 4 |
| Sleeping tab woken, to first frame / loaded (p95) | 152 / 232 ms | 23 / 37 ms | 954 → 3 |
| First render of the library | 787 ms | 70 ms | 2,410 → 65 |
| Swipe spring (2 × 0.5 s): frames delivered / over 1.5 frames | 9 / 2 and 1 / 1 | 61 / 1 and 60 / 1 | 997 / 1,952 → 45 / 48 |
| Main process memory for the library's rows | +142 MB | +1 MB | |
| All processes, after the run | 443 MB | 275 MB | |
| Idle 5 s, CPU of app + helpers | 1.3 % | 1.5 % | |

At 100 tabs a resident switch went from 17.0 / 29.2 ms to 8.3 / 12.7 ms and
a space switch from 78 / 102 ms to 44 / 46 ms; at 500 tabs from 55.7 / 66.6
and 294 / 442 ms to 8.3 / 12.5 and 45 / 51 ms. Idle CPU (1–1.5 %), idle
wake-ups (10–120/s, mostly Chromium's helpers) and tab-picture capture
(17–35 ms, 2.9 MB decoded at 480 px) vary run to run and did not change.
Several before/after pairs were run (reports kept outside the repository);
the table is the last pair.

What changed:

- **Rows observe only their own state** (`Browser/SidebarRowStates.swift`):
  every row used to read `BrowserState.activeItem` and `selection`, so a
  tab switch re-evaluated every row of the space (O(rows)). Now the window
  updates the two rows whose state changed.
- **Lazy sections** (`SpaceScroll`, Pinned and Today in `LazyVStack`): a
  render's cost follows the rows on screen, not the library. The time of a
  folder toggle was layout of the whole stack (12 bodies, 108 ms), not
  bodies. Each space keeps its own scroll position (it used to carry over).
- **The swipe's offset is read in a modifier of its own**, so a frame of
  the gesture no longer re-evaluates the sidebar's body.
- **Tab pictures have a policy** (`TabSnapshots`, `Browser/TabSwitcher.swift`):
  one capture per tab and page visit; at most 8 at once (the ⌃Tab
  switcher's cards), more wait and start as slots free, with one drain
  scheduled when the oldest request expires (no repeating timer). A request
  stops holding its slot after 3 s or when its tab closes, sleeps or
  navigates; a picture of an older visit is dropped, and a tab asked for
  again while its capture was lost gets another try. Another site drops
  the tab's picture; another path keeps it as the last view. Pictures stay
  in memory only and nothing about them is logged.

Not yet within budget: a space switch with 1,000 tabs (p95 62 ms against
50 ms for the first visual response; the new space's visible rows are made
in one frame), and the frame of the swipe spring where the space switch
happens (one frame of ~22 ms per spring at 120 Hz). GPU time
and device energy need Instruments or `powermetrics` (root) and were not
measured.

Self-tests with these changes, on a busy Mac: `--ux-test` 31 passed,
`--import-test` 35, `--sidebar-test` 38 (its one failure, a German string
checked under another language, fails on the base too). The full
`--selftest` passed 339–346 checks per run with 6–8 failures, all from
the focus- and timing-dependent set that also fails on the base in the
same conditions (Peek, downloads, ⌘W, extension popups, preview hover).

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

## Resource governor (2026-12-08)

Memory follows the work: [RESOURCE-GOVERNOR.md](RESOURCE-GOVERNOR.md).
Measured with `sydora/dev/resource-bench.sh`, before = `11be560`, after = the
same commit with the governor; 18 GB Mac, single runs, details and caveats
in [BENCHMARKS.md](BENCHMARKS.md#2026-12-08-resource-governor-before-and-after).

| Scenario (tabs / spaces) | Before, end of run | After | Why |
|---|---:|---:|---|
| developer (50 / 3) | 1,867 MB | 1,811 MB | under budget: nothing to do (noise) |
| power (150 / 6) | 4,596 MB | 3,517 MB (−23 %) | real macOS pressure warning during the run |
| ai (300 / 12) | 6,770 MB | 6,189 MB (−9 %) | over the 5.5 GB budget, no pressure |
| ai on a simulated 8 GB Mac | 6,770 MB | 4,020 MB (−41 %) | artificial budget |

Space switches stay ≤ 54 ms p95 for the interface in every everyday run;
tail latencies vary 2–3× between runs of the same code on a busy Mac, so
no latency change could be shown in the everyday runs. A switch to a space
whose page was hibernated reloads it (205–271 ms p95 in artificial runs).
Tab-switcher pictures are bounded (128 MB), before unbounded. Not met: the
30 % reduction without pressure on a large Mac (by design the governor does
not reclaim under budget). Soak: 20.6 h of developer cycles with 10 min
idle each (113 cycles), no upward drift (276–1,714 MB, idle CPU ≤ 0.6 %),
cut short by a full disk. Stress (500 tabs, one run each): finished with
the governor in 384 s; without it the run did not finish within 1 h.
Details: [BENCHMARKS.md](BENCHMARKS.md#soak-and-stress-2026-120809).

Regression gate, short of the constitution's (3 samples each instead of
5, under load; governor off vs on, `perf-compare.py`):
memory at the end −18 % (power) and −17 % (ai), idle CPU −28 % (power);
interface switch latency within noise in all three scenarios; one
regression: page-interactive after a switch in *ai*, 101 → 128 ms p95
(pages that were hibernated reload), accepted by the owner as the cost of
hibernation and recorded as `exceeded` in `sydora/perf/budgets.json`;
the follow-up is waking the next space's top page on switch intent. A
first round found the governor's
measurement on the main thread slowing switches; fixed (off the main
thread, the round's main-thread part 1.4 ms p50) and verified by a second
round. Details: [BENCHMARKS.md](BENCHMARKS.md#regression-gate-same-day-later).

## Per-profile history and the developer workload (2026-12-09)

The command bar's history index became one index per profile
(`sydora/docs/IDENTITY-ISOLATION.md`): every query carries the profile
(`WHERE profile = ?` on the `(profile, last_visit)` index), the search
cache is keyed by scope, and prompts are stripped from addresses before
they are stored. Measured with `selftest.sh --profile-history-test`
(2 synthetic profiles × 20 000 pages, 240 keystrokes, debug build,
shared Mac): p50 0.5 ms, **p95 10.1 ms** (samples 11.2, 7.7, 10.1),
p99 19.7 ms; budget p95 ≤ 50 ms.

The developer fixture benchmark (`sydora/dev/devplatform-bench.sh`,
13 tabs of issue lists, streaming chats, consoles and WebSocket
terminals; 3 alternating rounds against `main` 85e8f01): total footprint
median 548 MB vs 559 MB, same 16 renderers, same 18 requests and polls
in 60 s of idle, every page still in its working state — no regression.
Chrome could not be compared on that Mac: under macOS's memory-pressure
warning it discarded the tabs. Details and conditions:
`sydora/docs/DEVELOPER-WORKLOAD.md`.

## Space switch: fades and waking pictures (2026-12-09)

The window fades between spaces, the sidebar slides in 36 pt by direction,
the page left stays under the arriving one, and a waking tab shows its
last picture (sydora/docs/EXPERIENCE.md). `sydora/dev/ux-bench.sh`, 100
tabs, debug, M3 Pro 120 Hz, a busy Mac (load 8–12, a soak running), before
(85e8f01) and after alternating, two pairs:

| 100 tabs | Before p50 / p95 | After p50 / p95 | Sync p95 |
|---|---|---|---|
| Space switch, run 1 | 67.3 / 70.7 ms | 58.7 / 66.9 ms | 4.2 → 3.5 ms |
| Space switch, run 2 | 46.0 / 69.6 ms | 68.9 / 72.8 ms | 3.3 → 3.7 ms |
| Wake sleeping tab, run 1 | 26.0 / 42.2 ms | 21.1 / 24.3 ms | 12.0 → 11.4 ms |
| Wake sleeping tab, run 2 | 22.9 / 41.5 ms | 26.9 / 44.8 ms | 12.2 → 18.1 ms |

No change beyond the noise of a loaded Mac: the fades run in the render
server, and the main thread's part of a switch stays at 3–4 ms. The
waking picture is one layer with the tab's existing JPEG (no capture, no
encoding); a one-shot delayed call per waking tab caps it at 1.2 s.

Fix (same day): the page fades set the alpha of `pane.window`, which for a
Chromium page is Sydora's own window, so every switch faded the whole
window in, and a switch to a space with no page left it at 0 (invisible
until a restart). Only a page's own window (WebKit) is faded now; a
Chromium page's waking picture lies over it and fades out. No work added:
the same fades, on fewer layers.

## Interaction audit: favicon plates, Peek header, live-folder sign-in (2026-12-10)

Favicons get a plate where they would not reach 3:1 on a tile (their color
is measured once per image at 16 × 16 px and cached by image), Peek's bar
became the card's header, live folders refresh after a GitHub sign-in, and
the pinned section shows a New Folder button. `sydora/dev/ux-bench.sh`,
debug, M3 Pro 120 Hz, a Mac in use (load 6–7.6 of 11 cores), before
(acb4c5b) and after alternating, two pairs. p95 in ms, idle as CPU % p50:

| Action | Before, run 1 / 2 | After, run 1 / 2 | Bodies, run 1 / 2 |
|---|---|---|---|
| Resident tab switch, 100 tabs | 16.6 / 16.8 | 16.6 / 16.6 | 4 → 4 / 4 → 4 |
| Resident tab switch, 1,000 tabs | 25.0 / 16.6 | 16.7 / 16.6 | 2 → 2 / 2 → 2 |
| Space switch, 100 tabs | 69.8 / 135.1 | 62.4 / 40.6 | 46 → 48 / 46 → 46 |
| Space switch, 1,000 tabs | 68.5 / 87.1 | 62.0 / 51.1 | 46 → 46 / 46 → 46 |
| Folder open/close, 500 tabs | 16.7 / 17.2 | 24.1 / 16.7 | 4 → 6 / 4 → 4 |
| Idle 5 s, 100 / 500 / 1,000 tabs, run 1 | 1.6 / 3.6 / 1.5 | 4.1 / 14.1 / 0.4 | — |
| Idle 5 s, 100 / 500 / 1,000 tabs, run 2 | 4.5 / 4.7 / 1.6 | 9.1 / 3.9 / 0.5 | — |

Run 2 has the same body evaluations as before for every action; run 1 has
one or two more in three actions, which run 2 does not repeat. Timings
move both ways. Idle CPU is higher after in three of six samples and lower
in the other three: on this Mac the idle measure is not conclusive, and it
is to be measured again on a quiet one. What the change adds at rest is
nothing: no timer, observer, task or process. The color of a favicon is
measured once per image (NSCache), a theme's fills are three blends per
body, the sign-in refresh runs on a page load of github.com or on app
activation, only for signed-out folders, at most once per folder every 5 s.

## Interaction contract: control semantics and hit areas (2026-12-09)

Sydora's controls share one button style, VoiceOver names and roles, larger
hit areas without layout changes, and site-data clearing that joins
duplicate requests (sydora/docs/INTERACTION.md). `sydora/dev/ux-bench.sh`,
100, 500 and 1,000 tabs, debug, M3 Pro 120 Hz, a Mac in use (load 5–7 of
11 cores), before (71eaa77) and after alternating, two pairs. p95 in ms:

| Action | Before, run 1 / 2 | After, run 1 / 2 | Bodies |
|---|---|---|---|
| Resident tab switch, 100 tabs | 16.7 / 16.6 | 8.3 / 16.7 | 4 → 4 |
| Resident tab switch, 1,000 tabs | 16.6 / 16.6 | 16.6 / 16.6 | 2 → 2 |
| Space switch, 100 tabs | 30.0 / 43.4 | 40.4 / 43.2 | 46 → 46 |
| Space switch, 1,000 tabs | 48.4 / 43.0 | 43.9 / 41.1 | 46 → 46 |
| Folder open/close, 500 tabs | 18.9 / 18.6 | 10.7 / 16.6 | 4 → 4 |
| Idle 5 s, CPU % (p50), 500 tabs | 5.5 / 2.7 | 2.6 / 1.5 | — |

SwiftUI body evaluations are the same for every action (a new page varies
by one in both builds). Timings move both ways by about a frame, within
the noise of a loaded Mac; one idle sample (100 tabs, run 2: 7 % CPU) is an
outlier the other five idle samples of the candidate do not repeat. The
contract adds no timer, observer, task or process: accessibility modifiers
are evaluated with the body they belong to, hover stays `onHover` state,
and site-data clearing keeps at most 32 results and one one-shot timeout
per clear in progress.

## Content blocker on real pages (2026-12-25)

Engine `159.0.8154.59-2a9df2170e12` (not the pinned one; to be repeated on
Chromium 159.0.8154.113), lists `privacy-lists-20261224-1721`,
debug build, M3 Pro. The home page (or a list page) of 17 sites, blocker off
and then on in the same app: news from Peru, Spain, the UK and the US, a
shop, a forum, code hosting, video, weather and a speed test. The first
measurement of each site counts. Five sites were measured again: with the
blocker on they showed the same ad boxes; requests varied, most on
dailymail.co.uk (162–314).

| 17 sites together | Off | On |
|---|---|---|
| Visible ad boxes | 49, on 11 sites | 2, on 1 site |
| Requests | 4,422 | 2,647 |
| Downloaded | 142 MB | 102 MB |
| Requests blocked | 0 | 351 |

Requests fall by more than the blocked ones because a blocked script does
not load what it would have asked for. **Load times are not a result**: the
median went from 2.3 s to 1.3 s, but "off" ran first on nearly every site,
so "on" had a warmer cache. A fair comparison alternates the order and
clears the cache; it has not been done.

With a site exception (speedtest.net, elcomercio.pe, cnn.com) nothing is
blocked there and the ads return. speedtest.net opened its 10 WebSockets
without errors with the blocker on. A Wikipedia page had nothing blocked.

Seen with the blocker on: weather.com shows a notice about ad blockers that
can be dismissed; dailymail.co.uk loses its floating video and logs more
script errors (16–17, 2–3 without). rpp.pe and larepublica.pe kept empty ad
boxes (90 and 250 px at the top, more below); Sydora's own rules for them
(`sydora/privacy-ffi/src/sites.txt`, 2026-12-27) close them.

The cost per request and per page is in
[PRIVACY-ENGINE](PRIVACY-ENGINE.md), sections 3 and 4.2.

## Two windows on two displays, and the Rust core (2026-12-24)

Measured with `sydora/dev/two-window-bench.sh`: two windows filling two
displays, 300 synthetic tabs, a history of 35,000
pages. Main-thread CPU per action, **with the work the action leaves for
later** (SwiftUI updates, delayed layouts): the time neither window can draw.
Release build on both sides (Swift 6.3.3, Apple M3 Pro, load average 5–8),
three alternating runs, medians. Before = 971a847 with only the bench added.

| Action | Before | After | |
|---|---|---|---|
| A key in the command bar | 58.4 ms | **10.7 ms** | of which before the list draws, p95: 74.0 → 3.8 ms |
| History search and completion alone | 32.0 ms | **0.7 ms** | p95 36.0 → 1.5 ms |
| Music playing in a background tab, per 1/60 s | 6.2 ms | **0.3 ms** | for as long as it plays |
| Dragging the sidebar's edge, per event | 21.6 ms | **8.0 ms** | a 60 Hz frame is 16.7 ms |
| A page visit | 0.46 ms | 0.27 ms | no disk write on the main thread |
| Focus from one window to the other | 8.8 ms | 10.0 ms | no change beyond the spread (8.3–11.8 and 9.0–10.0) |
| Switching tabs | 6.7 ms | 6.1 ms | within the spread |
| Moving a window, per event | 1.2 ms | 1.2 ms | within the spread: a layout costs little while nothing changes size |
| Idle, both windows, all processes | 0.13 % of a core | 0.06 % | within the spread |
| Memory, all processes | 410 MB | 432 MB | the history is now in memory |

What changed:

- **History in Rust** (`sydora/core`, [RUST.md](RUST.md)): pages in memory in
  rank order with a small signature each; the disk behind a thread of its own.
- **Typed text against tabs in Rust**: Foundation's `contains` over every tab's
  title and address was 96 % of what a key still cost once the history was fast.
- **Equalizer in Core Animation** (`UI/Equalizer.swift`): a SwiftUI timeline
  redrew the sidebar's player 30 times a second in each window.
- **The sidebar's width** goes to the other windows when the drag ends
  (`Browser/SidebarResize.swift`), not on every event.
- **One look per change** (`Browser/WindowLook.swift`): a focus change applied
  the theme twice per window; the same look is not applied again.
- **Moving a window** lays out once per event, and twice more only after the
  last one, instead of three times per event.

A debug build of the app costs about the same in this bench (a key 56.1 ms,
the sidebar 23.0 ms, one run): the time was in SQLite, Foundation and SwiftUI,
which are optimized either way.

## Open items, by expected impact

1. ~~The Swift layer ships unoptimised because of the Swift 6.2 crash~~:
   since 2026-12-13 the release build is optimised and needs Swift 6.3,
   on which the crash does not occur ([KNOWN-ISSUES](KNOWN-ISSUES.md)).
2. ~~History queries still run on the main thread (now ~10–20 ms)~~: from
   memory since 2026-12-24, under 2 ms at p95 (above). What moves to Rust
   next: [RUST.md](RUST.md).
3. ~~Library.json is decoded three times before Chromium starts~~: once
   since 2026-12-08 (above).
4. Built-in content scripts run in every frame (`media.js` in an isolated
   world, `protected-content.js` in all frames).
5. ~~`scripts/memory-bench.sh` measures with background throttling off; add
   an everyday mode.~~ Done: `sydora/dev/resource-bench.sh`
   ([BENCHMARKS.md](BENCHMARKS.md)). Integrations are measured with their
   own scripts, listed in `sydora/perf/budgets.json`.

## How to measure

- Two windows on two displays: `sydora/dev/two-window-bench.sh`, before and
  after, alternating, same build configuration.
- History in SQLite: copy the index (`sqlite3 "file:…/History.sqlite?mode=ro"
  ".backup /tmp/h.sqlite"`) and time the statements in `Model/History.swift`
  with `.timer on`. Never measure on the live file.
- Memory, CPU and latencies in everyday conditions, 50–500 tabs:
  `sydora/dev/resource-bench.sh` ([BENCHMARKS.md](BENCHMARKS.md)).
- Memory over real sites: `scripts/memory-bench.sh` (see its header).
- Perceived speed (sidebar, switches, swipe, idle): `sydora/dev/ux-bench.sh`,
  before and after, same build configuration; compare with
  `sydora/dev/ux-bench.sh --compare before.json after.json`.
- Main thread: Instruments › Time Profiler on a `sydora/dev/run.sh` build.
