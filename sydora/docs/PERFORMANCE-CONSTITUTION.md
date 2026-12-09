# Performance constitution

> **Performance is a feature. Every integration must earn its resource budget.**

Sydora will keep growing: workspaces, live folders, a Git client, agent
tools, more integrations. The number of features installed must not decide
how much memory, CPU, energy or network the browser uses. This file is the
**canonical** statement of how Sydora stays fast; `AGENTS.md` points here and
nothing else repeats it. Measurements live in [PERFORMANCE.md](PERFORMANCE.md),
the page lifecycle in [RESOURCE-GOVERNOR.md](RESOURCE-GOVERNOR.md) (when present),
budgets in [`sydora/perf/budgets.json`](../perf/budgets.json).

Compliance does not depend on this text alone: the rules marked
**[enforced]** are checked by code (unit tests, the self-test, CI); the
others are review rules, checked against the integration contract below.

## The fifteen rules

1. **Lazy initialization.** Nothing starts because it exists. An
   integration initializes on first use (a folder created, a panel opened),
   not at launch. **[enforced]** for Live Folders: dormant without folders
   (`--livefolders-test`).
2. **Zero unnecessary background work.** No timer, poller, observer or
   process runs for a feature nobody uses or sees. Hidden is not "in use".
   **[enforced]** Live Folders: no timer when dormant, hidden spaces never
   refreshed on a timer.
3. **Event-driven execution.** React to events (shown, clicked, a
   notification, a file change) instead of polling. Where polling is
   unavoidable (a remote service without push), one coalesced timer per
   integration with a tolerance, never one per item.
4. **Bounded memory and storage.** Every cache, queue, log and history has
   an explicit bound (entries or bytes) and an eviction rule. Nothing grows
   with the length of a session. **[enforced]** `BoundedCache`.
5. **Incremental computation.** Update what changed, not everything: no
   redraw, save or re-parse when the answer is unchanged. **[enforced]**
   `LiveFolders.apply` returns false and touches nothing on an unchanged answer.
6. **Cancellation and backpressure.** Every long or remote operation can be
   cancelled; work nobody waits for is not started; queues have limits;
   failures back off with jitter. **[enforced]** `FetchCoordinator`,
   `RequestGate` tests.
7. **Structured concurrency.** Tasks have an owner and end with it (task
   groups, tasks stored and cancelled by their owner). No detached work
   without a handle. Main thread: bookkeeping only (see AGENTS.md).
8. **Native-first interfaces.** Internal tools are Swift, AppKit and
   SwiftUI. No WebView, renderer, Electron or second runtime to show or fetch
   metadata. Chromium renders the web, not Sydora's tools.
9. **Shared infrastructure.** One request coordinator, one lifecycle model,
   one memory-pressure source, one cache type. A new integration uses
   `sydora/integrations` (`IntegrationLifecycle`, `RequestGate`,
   `FetchCoordinator`, `BoundedCache`) instead of writing its own.
10. **Adaptive resource management.** Behaviour follows the Mac's real
    state: memory pressure, thermal state, Low Power Mode, whether the user
    is here. Not fixed percentages of RAM. **[enforced]** lifecycle tests.
11. **Local-first processing.** Work happens on the Mac. No mandatory server,
    no external telemetry. Network only for what the user asked to see.
12. **Measurable performance.** A change that claims to be faster comes with
    numbers measured before and after, on the same Mac and build kind
    ([PERFORMANCE.md](PERFORMANCE.md)); an integration states its budget and
    how it is measured. Estimates are labelled as estimates.
13. **Data integrity and security invariants.** Never trade correctness,
    isolation or security for numbers: no weaker sandbox, site isolation or
    profile isolation; caches and deduplication never cross identities
    (profiles). **[enforced]** identity is part of every request key
    (`identitiesNeverShareAnswers`, `profilesStayApart`, `--livefolders-test`).
14. **Explicit ownership and lifecycle.** Every integration has an owner
    object, a state (`IntegrationState`) and a documented start and stop. When
    it stops, its tasks, timers, observers, processes and caches go with it.
    **[enforced]** for Live Folders (`resetReleasesEverything`, self-test).
15. **Prevention of regressions.** Deterministic properties are tested in CI;
    quantitative ones are compared on a reference Mac with the policy below.
    A budget is never raised to hide a regression.

## Integration states

`IntegrationLifecycle` (`sydora/integrations`) is the one state machine for
internal tools. Pages have their own lifecycle (the resource governor); the
two are complementary: this one governs Sydora's own work, that one
Chromium's renderers.

| State | Behaviour |
|---|---|
| dormant | Disabled or no consumers: no timers, tasks, observers, processes or cache. |
| cached | Keeps what it fetched; works only when asked (shown, clicked). |
| background | Strictly necessary periodic work at a slow cadence, budgeted. |
| active | Visible and in use: normal cadence. |
| busy | An explicit user operation runs; may exceed the background budget while it lasts. |

Hysteresis: an integration stays active for `demoteAfter` after it is
hidden (quick space switches don't flap), and background work resumes only
`recoverAfter` after pressure, heat or Low Power Mode end. Critical memory
pressure or critical heat: only explicit work (cached). A state change has
real effects: the concurrency limit changes at once, the timer is replaced
or removed, dormant releases everything.

## Integration contract

Every integration (a feature that runs code without the user waiting on it
right now) has an entry in [`sydora/perf/budgets.json`](../perf/budgets.json),
checked by `sydora/tools/perf_budgets.py` in CI. It answers:

| Key | Question |
|---|---|
| `resources` | What it consumes (memory, CPU, network, disk, processes). |
| `initializes` | When it initializes. |
| `starts_work` | When it starts working. |
| `stops_work` | When it stops working. |
| `memory` / `disk` | What it keeps in RAM and on disk, and the bound. |
| `cancellation` | How its operations are cancelled. |
| `pressure` | What it does under memory pressure, heat, Low Power Mode. |
| `shared_infrastructure` | Which shared pieces it uses instead of its own. |
| `measurement` | How its impact is measured and verified (tests, benchmark). |
| `essential_under_degradation` | What must keep working when resources are short. |
| `lifecycle` | The states it uses. |
| `budgets` | Metric → target, unit, `status` (`hypothesis`, `measured`, `exceeded`), evidence. |

Extra keys are allowed (a domain state machine, acceptance metrics); the
checker requires these. A pull request that adds an integration without an
entry, or that references an unknown metric, fails CI.

## Budgets

Initial engineering hypotheses (P001); each entry says whether it was
measured. Incremental means attributable to the integration, not shared
browser cost; shared memory is counted once (`footprint`).

| Metric | Target |
|---|---:|
| RAM incremental, module disabled | ≤ 1 MB |
| RAM incremental, GitHub in background | ≤ 15 MB |
| RAM incremental, Git idle | ≤ 5 MB |
| RAM incremental, future Git client active | ≤ 100 MB |
| CPU per idle integration, 5-min average | ≤ 0.5 % of a core |
| Warm workspace switch, p95 | ≤ 50 ms |
| Visual response to interaction, p95 | ≤ 16.7 ms at 60 Hz |
| Future Git client open from cache, p95 | ≤ 150 ms |
| Persistent Git processes, module disabled | 0 |
| Duplicate equivalent concurrent requests | 0 |
| Extra renderers for native Git tools | 0 |

Explicit user operations may exceed a budget temporarily when they are
bounded, cancellable, keep the interface responsive and give the resources
back afterwards. A budget found unsuitable is changed only with the reason,
the evidence, the conditions and a verifiable alternative, in the same
change as `budgets.json`.

## Regression gate

Two kinds of control, never mixed:

**Deterministic, in CI on every pull request** (shared runners): concurrency
limits, cancellation, deduplication, cache bounds, lifecycle transitions,
identity isolation, absence of work when dormant, the budget manifest. These
are pass/fail properties, stable on any machine: `swift test --package-path
sydora/integrations`, `sydora/tests/perf-budgets.test.sh`, and
`selftest.sh --livefolders-test` where the app is built.

**Quantitative, on a reference Mac** (never on shared runners: their noise
is larger than the effects): RAM, CPU, energy, frame pacing, latency,
start-up, navigation, workspace switches, reactivation, reclamation.
Procedure:

1. Same Mac, same macOS, same toolchain, same engine (`engine.lock`), same
   build configuration; never debug against release, never two Macs.
2. Base and candidate built from clean commits, run one after the other,
   nothing heavy running (`uptime` load below the core count), ≥ 5 samples
   each (benchmarks with long phases: ≥ 3).
3. Compare with `sydora/dev/perf-compare.py base.jsonl candidate.jsonl`: a
   metric regresses when its median is worse by more than **5 %** *and* the
   difference is larger than the spread of the base samples (max − min).
   A regression blocks acceptance until it is explained or fixed; a
   difference within the spread is reported as noise, not as a result.
4. Record hardware, macOS, toolchain, engine, configuration, commit,
   conditions, samples, median, percentiles and spread with the numbers
   (PERFORMANCE.md).

Long runs (24 h, 72 h) are reported only for the duration actually observed.

## Where this applies

Every change in `App/` and `sydora/` that adds or changes background work,
a cache, a timer, an observer, a process or a network call. Reviewers ask
the contract's questions; a missing answer is a missing feature.

A network call also follows [PRIVACY-CONSTITUTION.md](PRIVACY-CONSTITUTION.md):
it names its identity (`ChromiumFetch`), its host is in the egress registry
with a purpose, and privacy wins when the two conflict.
