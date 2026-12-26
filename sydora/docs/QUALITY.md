# Quality contract and test tiers

Sydora aims to be reliable in its basic operations under heavy use for days,
not to pile up features. This file says how that is checked, and what every
change has to justify. It builds on what exists (the app's self-test,
`sydora/dev/*.sh`, the CI in `.github/workflows/`); it adds no service,
daemon or framework. Performance (RAM, CPU, GPU, energy, latency, budgets,
the regression gate) is governed by
[PERFORMANCE-CONSTITUTION.md](PERFORMANCE-CONSTITUTION.md); this file does
not repeat it.

## Invariants

- State is preserved by design: saving resources never silently destroys
  the user's work (tabs, navigation, forms, sessions).
- Predictable interactions; contexts (profiles, spaces, private windows)
  stay isolated, and a tab whose context is unknown is never guessed into
  another one.
- Stability before features; quality is measured, not asserted.

## Test tiers

| Tier | What | Where it runs | Gate? |
|---|---|---|---|
| 1. Fast quality gate | Deterministic, focus-free self-test suites: core contracts, persistence, isolation, state handling, deterministic regressions | `sydora/dev/gate.sh`; CI job `build` on every PR and push to `main` | **Yes** |
| 2. Desktop integration | Real interaction: keyboard, focus, navigation, scroll, tabs, windows, spaces, renderer crashes | Full self-test `sydora/dev/selftest.sh`; `sydora-selftest-full.yml` by hand; a quiet Mac | No (focus-dependent checks fail on shared runners, `KNOWN-ISSUES.md`) |
| 3. Performance regression | Quantitative: latency, memory, CPU, energy, disk writes | A reference Mac, per the constitution's "Regression gate" (`sydora/dev/perf-compare.py`); numbers in `PERFORMANCE.md` | Blocks acceptance on a regression; never on shared runners |
| 4. Endurance | Long sessions, memory pressure, sleep/wake cycles, leaks, recovery | By hand on a dedicated Mac, isolated data (`sydora/dev/run.sh`) | No; **pending** (see below) |

Rules:

- A suite enters tier 1 only after it passes repeatedly on a shared runner
  with no focus. Never add `continue-on-error`, skip lists, removed checks or
  relaxed expectations to make a tier pass. A flaky check is fixed or moved
  to tier 2, with the reason in `KNOWN-ISSUES.md`.
- Long-running tests stay out of tier 1.
- Every gate suite runs on synthetic data in the self-test's own folder;
  none touches a real profile.
- `--memory-bench` turns background throttling off: its numbers are an
  upper bound, not everyday use (`KNOWN-ISSUES.md`).

### Tier 1 suites

`sydora/dev/gate.sh --list` prints them. Today:

- `--import-test`: browser import, per-profile isolation (separate user-data
  folders, re-encrypted cookies), `Library.json` across a restart, Chromium's
  session files cleared.
- `--identity-test`: tab identity per profile and space
  (`ExternalOpenPolicy`): the same address open in two profiles stays two
  tabs, an extension's tab stays in its profile, a private profile's tab
  never enters the library, no duplicate tabs at launch, legitimate duplicates
  later. It also prints which external-tab bridge the engine binary in use
  really has (`info engine external-tab context bridge: …`).
- `--livefolders-test`: Live Folders lifecycle, sharing and limits against a
  fake GitHub (the constitution's enforced rules).

Candidates, added once they pass on a runner: library recovery and
navigation-state persistence (`--reliability-test`), the resource governor
(`--governor-test`), the interaction contract (`--interaction-test`,
`INTERACTION.md`; without the Accessibility permission its accessibility
checks print SKIP, never ok). CI's build job also runs the privacy regression gate
(`sydora/dev/privacy-gate.sh`), owned by the security standard.

### Tier 2: renderer crashes

`--release-test` crashes a real renderer (`chrome://crash`) and checks that
the crash is recorded, that no tab leaves the sidebar, that another tab keeps
running with its page state, and that the crashed tab loads a page again.
It does so three times on one tab (crash, kill, crash), and first runs two
launches of its own on one data folder: a renderer crashes and the app quits
on its own, then the relaunch brings both tabs back with their identity, the
crashed one loads and survives a second crash. Each launch must end by
itself (exit 0, no signal).
With engine 158.0.8127.91 the whole app crashed at that step. The pinned
159.0.8154.113 carries the renderer guard and passes all 67 checks
(2026-12-26, runs 51869793752 and 51869804578).

## Reference scenarios

Proposed for tiers 3 and 4, **no results yet**; a result is reported only
for the duration and size actually run:

- 100, 500 and 1,000 tabs **registered** across several spaces and profiles.
  Registered is not resident: most tabs are references in the library with
  no page loaded.
- Sessions of 24 h, 72 h and 7 days.

## What every change justifies

Besides the constitution's integration contract (resources, lifecycle,
budgets), a PR that adds or changes behaviour states its impact on:

| Dimension | Contract |
|---|---|
| Persistence | Verifiable continuity, safe recovery; nothing the user had is lost silently. |
| Isolation | Profiles, spaces and private windows never share state or tabs. |
| Security | No control weakened for performance. |
| Privacy | Minimal data, kept locally where it applies. |
| Scalability | Controlled behaviour with many profiles, spaces and tabs. |
| Maintainability | Reuse, simplicity, easy Chromium updates. |

## Pending

- Tier 4 (endurance) has no automated runner yet; its scenarios above are
  unvalidated.
- No measured baseline exists yet for the reference scenarios.
