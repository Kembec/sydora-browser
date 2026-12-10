# Benchmarks

How Sydora's resource use is measured, so that a change is judged by
numbers and not by how it feels. The tool is `sydora/dev/resource-bench.sh`
(outside the app) with the app's `--resource-bench` mode
(`App/Sources/Sydora/SelfTestResourceBench.swift`, inside it).

## Conditions

Three kinds of run, never mixed in one comparison:

| Kind | What | Use |
|---|---|---|
| **Controlled benchmark** (this tool) | Synthetic pages from `127.0.0.1`, fixed seed, fixed scenario, the self-test's own data folder, Chromium's normal background throttling **on**, no probe extension, the window in the background (it never takes the focus). | Before/after comparisons. Both builds on the same Mac, same engine (`sydora/engine.lock`), same page profile, one after the other, nothing else heavy running (other sessions' builds are waited for). |
| **Artificial stress** | The `stress` scenario, or `custom:` scenarios, or a simulated smaller Mac. | Finding limits and failure modes; not representative of a day. |
| **Everyday use** | A real profile over days. | Not measured by this tool. The governor logs its decisions (`resource governor: …`) so a day's behaviour can be read back. |

Sydora's `scripts/memory-bench.sh` runs under the full self-test's
switches (background throttling off, probe extension loaded); its numbers
are not comparable with these.

### Pages

Each synthetic page is an "app": 1,500 DOM rows, `PAGE_MB` (default 6) MB of
live JavaScript arrays, an input field, and a 1 s timer doing a little
work (as dashboards, chats and docs do), so background CPU shows up too.
No network beyond the local server; the same bytes in every run.

### Scenarios

| Scenario | Tabs | Spaces | Tabs opened during the "day" |
|---|---:|---:|---:|
| developer | 50 | 3 | 50 |
| power | 150 | 6 | 120 |
| ai | 300 | 12 | 160 |
| stress | 500 | 20 | 200 |

All tabs exist (registered) from the start; only the ones the day opens
are ever loaded. The day: open tabs one after another, 70 % of them in the
first third of the spaces ("hot" spaces), and every third step go back to
one of the last eight tabs. Fixed seed: every run opens the same tabs in
the same order.

## Phases and what is measured at each

The app prints `STEP bench wait <phase>` and waits until the script has
measured and acknowledged it, so both sides measure the same moment.

| Phase | Starts | Ends |
|---|---|---|
| setup | library replaced | measured before any page loads |
| work | first tab opened | last tab of the day opened and loaded |
| settle | end of work | `SETTLE` seconds later (default 150): the governor has had time to act; background CPU is measured over this window |
| switch | first space switch | `SWITCHES` (60) switches through the spaces in order |
| restore | `RESTORES` (20) background tabs hibernated on purpose (the same call in every build) | each shown again |
| cycle-N | | `CYCLES` (3) rounds of 3 random tabs in every space: growth across repeated cycles |
| done | | then the app quits and leftover helper processes are counted |

At each phase, from outside:

- **Physical footprint** (`footprint`, the measure Activity Monitor calls
  "Memory") of every process below the app, by type: browser (the app
  process and non-Chromium helpers), GPU, renderers, other Chromium
  helpers, agent runs. `total_mb` is footprint's own summary across all of
  them, which counts shared memory once (no double counting).
- Renderer and process counts; CPU time of all of them (and % since the
  previous phase); system swap used, compressor size and free-memory
  percentage (`memory_pressure`); the app's own counts: registered,
  resident, visible, frozen, hibernated, cold.

Inside the app, latencies with p50/p95/p99 (nearest rank, milliseconds):

| Result | Starts | Ends |
|---|---|---|
| `open-new-tab content_ms` | `select` of a never-loaded tab | page loaded, not loading, on its URL (polled every 5 ms) |
| `switch-recent-tab content_ms` | `select` of one of the last eight tabs | same |
| `switch-space ui_ms` | call to `switchSpace` | it returns: sidebar, state and the space's last tab selected (the visual transition) |
| `switch-space content_ms` | call to `switchSpace` | the shown tab's page has content |
| `switch-space interactive_ms` | call to `switchSpace` | the shown page answers a script with `document.readyState == "complete"` (its main thread is free) |
| `restore-hibernated content_ms` / `interactive_ms` | `select` of a hibernated tab | content / interactive as above |

LCP and INP are not reported: on synthetic local pages they measure the
page, not the browser. They become meaningful with the `sites` mode of
`scripts/memory-bench.sh` (real sites) — not part of this run.

## Run it

```sh
App/build.sh
sydora/dev/resource-bench.sh --scenario power --label governor
SYDORA_GOVERNOR=off sydora/dev/resource-bench.sh --scenario power --label off   # same build, governor off
```

Results land in `App/build/bench/<label>-<scenario>-<time>/`:
`results.tsv`, `bench.log`, `app.log`, `meta.txt`. The script stops the run
if the Mac's free memory falls below `MIN_FREE` % (default 15).

## Results

### 2026-12-08: resource governor, before and after

- **Machine**: Apple silicon, 11 cores, 18 GB, macOS 26.6. Other agent
  sessions were active on the Mac (load average 8–30 during the runs), so
  latencies carry noise; the control run below shows how much.
- **Builds**: "before" = commit `11be560` unchanged; "after" = the same
  commit with the governor (on by default). The same engine
  (158.0.8127.88) for both; built once each, run one after the other.
- **Settings**: defaults (`SETTLE=150 SWITCHES=60 RESTORES=20 CYCLES=3
  PAGE_MB=6 PAGE_NODES=1500`). One run per row: no confidence intervals.
- **Memory** is the de-duplicated total of all Sydora processes (`footprint`
  summary) at the end of a phase. *settle* = after the day's tabs were
  opened and 150 s idle; *done* = after the switch, restore and cycle
  phases.

| Scenario | Build | settle MB | done MB | renderers at done | Δ done |
|---|---|---:|---:|---:|---:|
| developer | before | 1,825 | 1,867 | 52 | |
| developer | after | 1,737 | 1,811 | 52 | −3 % (noise) |
| power | before | 4,048 | 4,596 | 134 | |
| power | after, governor **off** (control) | 3,970 | 4,511 | 133 | −2 % (noise) |
| power | after | 3,442 | 3,517 | 104 | **−23 %** |
| ai | before | 5,220 | 6,770 | 204 | |
| ai | after | 5,219 | 6,189 | 177 | **−9 %** |

Why: on an 18 GB Mac the budget's high-water mark is 5.5 GB, so in
*developer* nothing is reclaimed (no page is old enough either: the age rule
starts at 120 min). In *power* macOS raised a real memory-pressure warning
during the run; the budget fell to 3.7 GB and 22 tabs were hibernated
(`over-budget`). In *ai* the footprint passed 5.5 GB without pressure and
32 tabs were hibernated; at 4 per round and one round per 30 s (plus a
follow-up 10 s later) reclaiming lags behind a fast-growing session, so the
footprint ended above the mark.

| Scenario | Build | switch space UI p50 / p95 / p99 ms | switch, page interactive p95 | restore hibernated p95 | open tab p95 |
|---|---|---|---:|---:|---:|
| developer | before | 15.7 / 17.2 / 19.9 | 49.7 | 74.5 | 81.3 |
| developer | after | 17.7 / 22.0 / 90.3 | 65.8 | 73.0 | 82.5 |
| power | before | 17.9 / 20.3 / 95.1 | 72.6 | 115.6 | 119.2 |
| power | after, governor off (control) | 15.6 / 28.2 / 160.3 | 205.8 | 244.8 | 192.7 |
| power | after | 13.7 / 53.8 / 233.0 | 176.6 | 425.2 | 305.2 |
| ai | before | 18.4 / 23.4 / 115.0 | 84.1 | 117.3 | 155.5 |
| ai | after | 7.8 / 18.2 / 39.7 | 96.1 | 147.9 | 244.0 |

The control run (same build, governor off) is as slow as the governed one
in several columns: at this machine load, tail latencies differ by 2–3×
between runs of the same code, and single runs cannot show a latency change
smaller than that. The everyday runs show no latency change that stands
out from this noise. The cost of reclaiming shows clearly in the artificial
runs below: a switch to a space whose page was hibernated reloads it
(content p95 205–271 ms against ~20 ms).

#### Regression gate (same day, later)

Modelled on the constitution's gate ([PERFORMANCE-CONSTITUTION.md](PERFORMANCE-CONSTITUTION.md#regression-gate)),
but it does not meet it: 3 samples per side instead of 5, and a busy Mac
instead of a load below the core count. "Noise" below means within the
spread of 3 samples taken under load; it is weaker evidence than it reads.
One build (commit `58b9f86`, then `4a7463c` for the second developer
round), the governor off (`SYDORA_GOVERNOR=off`, the rollback path, which
runs the previous code) against on, runs interleaved off/on, 3 samples each,
compared with `sydora/dev/perf-compare.py` (samples from
`sydora/dev/resource-bench-jsonl.py`). Base and candidate are the same
binary because the base commit has no benchmark mode. Load average 3–16
(other sessions on the Mac). macOS raised a real memory-pressure warning
in every governed *power* run and in two of three *ai* runs.

| Metric (median of 3) | Off | On | Verdict |
|---|---:|---:|---|
| power, memory at done | 4,553 MB | 3,737 MB | improved −18 % |
| power, memory after idle (settle) | 3,981 MB | 3,490 MB | improved −12 % |
| power, idle CPU | 8.7 % | 6.3 % | improved −28 % |
| power, switch space UI p95 | 18.7 ms | 21.3 ms | noise |
| ai, memory at done | 6,800 MB | 5,653 MB | improved −17 % |
| ai, memory after idle | 5,244 MB | 4,800 MB | improved −8.5 % |
| ai, switch space UI p95 | 20.4 ms | 22.2 ms | noise |
| ai, switch space, page interactive p95 | 101 ms | 128 ms | **regression +26 %** |
| developer, memory at done | 1,843 MB | 1,924 MB | noise |
| developer, switch space UI p95 | 14.0 ms | 13.2 ms | noise |
| developer, open tab p95 | 152 ms | 129 ms | improved −15 % |

The first developer round (`58b9f86`) showed small regressions in switch
latency (UI p95 17.0 → 20.0 ms) although the governor took no action
there: its 30 s round read every process's rusage and path on the main
thread. Since `4a7463c` that measurement runs off the main thread; the
round's main-thread part takes 1.4 ms p50, 2.9 ms max, and the developer
gate shows no regression (table above). The *ai* interactive regression,
accepted by the owner on 2026-12-08 and recorded as `exceeded` in
`sydora/perf/budgets.json` (`workspace_switch_interactive_p95_ms`), is
the price of reclaiming: a space switch that lands on a hibernated or
recently restored page waits for it to load; the interface itself (UI
column) is not slower. One base developer run of the first round was lost
(the script was edited while it ran) and is excluded.

#### Soak and stress (2026-12-08/09)

Build `02f6c78` (the tree merged as #11), debug, 18 GB Mac shared with
other sessions (builds, installs and self-tests ran during both).

**Soak**: the *developer* scenario (50 tabs, 5 spaces), then cycles of
visits and switches, each followed by 10 minutes idle (`CYCLES=200
CYCLE_IDLE=600 MAX_SECONDS=86400`). It ran **20.6 hours, 113 cycles**, and
was then cut short because the disk filled up (the script could not write
a temporary file); the app did not crash and left no processes behind.

| Cycles | Mean footprint | Mean CPU |
|---|---:|---:|
| 1–20 | 1,092 MB | 0.5 % |
| 21–40 | 464 MB | 0.2 % |
| 41–60 | 911 MB | 0.4 % |
| 61–80 | 542 MB | 0.5 % |
| 81–100 | 603 MB | 0.6 % |
| 101–113 | 742 MB | 0.4 % |

Footprint ranged 276–1,714 MB (the high end is the first cycles, before
idle pages were first frozen and hibernated); renderers went from 51 to 23.
No upward drift over 20 hours. A single run: it shows no leak at this
scale, not a bound.

**Stress** (500 tabs, 20 spaces, one cycle, one run each, under load 8–12):

| | Governor on | Governor off |
|---|---|---|
| Outcome | finished in 384 s | aborted at the 1 h limit, stuck in the space-switch phase |
| Footprint after idle (settle) | 5,224 MB, 157 renderers | 6,499 MB, 201 renderers |
| At the end | 6,305 MB, 190 renderers | — |
| Switch space, UI p95 | 24.6 ms | not reached |
| Switch space, page interactive p95 | 130 ms | not reached |
| Orphan processes after quit | 0 | 0 |

One run per side on a busy Mac: an indication, not a gate result.

#### Artificial runs (not representative of a day)

| Run | settle MB | done MB | Δ vs before | switch content p95 | Notes |
|---|---:|---:|---:|---:|---|
| ai, simulated 8 GB Mac (`--governor-memory-gb 8`) | 2,201 | 4,020 | −58 % / −41 % | 270.6 ms | 132 `over-budget` hibernations; switching to a space means reloading its page. |
| power, times ÷ 20 (`--governor-time-scale 20`) | 343 | 2,033 | — | 205.0 ms | 96 `idle-freeze` freezes, then a real pressure warning turned the 15 min (÷20 = 45 s) rule on and 120 tabs were hibernated; the two effects are mixed in this run. |

#### Targets

| Target | Result |
|---|---|
| Warm space switch p95 < 100 ms | **Met** for the interface (≤ 54 ms in every everyday run). When the space's page was hibernated the switch is not warm: content p95 205–271 ms in the artificial runs. |
| ≥ 30 % less memory than the comparable baseline | **Not met** at 18 GB without pressure (−3 % developer, −9 % ai). −23 % under a real pressure warning; −41 % with an 8 GB budget. The governor reclaims only when over budget or under pressure, by design. |
| Bounded growth per idle tab | Pictures are now bounded (128 MB, before unbounded). Renderer growth from cycling is bounded by the budget only above the high-water mark. Over 20.6 hours of cycles (soak above) the footprint showed no upward drift. |
| 24 h stability | **Partly met**: 20.6 h soak (113 cycles, developer scenario), no upward drift, then cut short by a full disk. |
| No orphan processes | Met: 0 helpers left after quitting, in every run. |
| No loss of protected work, isolation or agent continuity | Met in the self-test (`--governor-test`, 34 checks): typed text, leases, races with showing and agents, profile per space under fast switches, and an agent over the real MCP server with a scripted client (reads a hibernated tab, keeps it across a space switch, releases it when the chat closes, a wrong token gets 401). Not tested with a language model driving the tools. |

Raw results (`results.tsv`, logs) are written to `App/build/bench/`
(git-ignored); rerun with the commands in "Run it".
