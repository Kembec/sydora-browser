# Developer workload: services, matrix and benchmark

Sydora is tuned for developers who keep Linear, ChatGPT, Claude, Gemini,
Cloudflare, GCP, AWS and Azure open all day. This page holds what Sydora
declares about those services, the compatibility matrix, and the
benchmark that measures the workload. Rules for background work, caches
and budgets are in [PERFORMANCE-CONSTITUTION.md](PERFORMANCE-CONSTITUTION.md);
identity and prompt rules in [IDENTITY-ISOLATION.md](IDENTITY-ISOLATION.md).

## Service registry

`sydora/integrations/Sources/SydoraIntegrations/ServiceRegistry.swift`:
plain data (id, name, kind, hosts, prompt entries), no observer, no
network, no per-service code or SDK. It is used where it removes special
cases: stripping prompts before Sydora stores an address. A field is added
only when code reads it; facts not verified for a provider stay out (no
guessed prompt parameters, no guessed account-switch parameters).

Deliberately **not** in the registry: keep-awake exceptions for AI or
cloud domains (sleep decisions come from observed signals and the user's
manual protection, never from the domain), per-service DOM automation,
user-agent changes, billed APIs.

## Compatibility matrix

Status: **PASS** / **FAIL** measured here; **NOT RUN** needs something
not available (named); **N/A** does not apply. A fixture row says how
Sydora handles a *traffic shape* offline; it says nothing about the real
service. A real row needs an authorized test account and a reference Mac;
none was available for this change, so every real row is NOT RUN.

| Service | Real scenarios (authorized test account) | Real | Fixture shapes (`sydora/bench/devplatforms`) | Fixture |
|---|---|---|---|---|
| Linear | Issues, projects, navigation, shortcuts | NOT RUN | 2 000-issue list, keyboard navigation, idle sync WebSocket | PASS (n = 3) |
| ChatGPT | Streaming, long conversations, files | NOT RUN | 400/800-message conversation, SSE stream, slow 8 MB upload | PARTIAL: stream PASS (n = 3); long conversation, upload NOT RUN |
| Claude | Projects, Artifacts, streaming | NOT RUN | project chat with SSE stream, chat beside animated sandboxed preview | PASS (n = 3) |
| Gemini | Sign-in, conversations, Canvas | NOT RUN | conversation, Canvas preview | PARTIAL: conversation PASS (n = 3); Canvas NOT RUN |
| Cloudflare | Dashboard, DNS, Workers, Access, Turnstile | NOT RUN | widgets with 15 s poll, DNS form with unsaved input | PARTIAL: DNS form PASS (n = 3); Workers NOT RUN |
| GCP | Console, Logs Explorer, Cloud Shell | NOT RUN | widgets + live log tail (SSE), WebSocket terminal | PASS (n = 3) |
| AWS | Console, switch role, CloudShell, CloudWatch | NOT RUN | widgets with 15 s poll, WebSocket terminal | PASS (n = 3) |
| Azure | Portal, switch tenant, Cloud Shell, Monitor | NOT RUN | widgets with 15 s poll, WebSocket terminal | PASS (n = 3) |

A fixture PASS means: in the developer scenario (13 tabs, below), every
page of that shape was still in its working state at the end of the
idle window, with its stream, poll or WebSocket alive, in Sydora. The
shapes only in other scenarios were not run for this change. Keyboard
navigation is not measured by the benchmark.

Turnstile, Access, sign-in, role and tenant switches cannot be emulated
meaningfully offline; they are only in the real rows.

## Benchmark

`sydora/dev/devplatform-bench.sh [app|chrome] [developer|idle] [runs]`
starts the fixture server (`server.py`, standard library, 127.0.0.1),
opens the scenario's fixtures as tabs (Sydora: the self-test's
`--memory-bench` path, each tab selected once; Chrome: a throwaway
`--user-data-dir`, the same URLs), waits `SETTLE` seconds, then measures:

- **Memory**: de-duplicated physical footprint of the whole process tree
  (`footprint`'s summary, shared memory once; the same method as
  `resource-bench.sh`) and each process type's own footprint.
- **Idle** (`IDLE` seconds, nothing touched): CPU %, energy impact (`top`
  POWER), requests the fixtures received (hidden-tab polling and tails:
  work without a consumer).
- **Continuity**: fixture sessions ended during the run (terminal or sync
  socket closed, stream or upload interrupted) and each page's own state.

Not measured by this script: tab and workspace switch latency (the
resource governor's `resource-bench.sh` measures space switches with
p50/p95/p99), sleep/restore cost, 24 h runs. Command-bar latency is
measured in-app by `--profile-history-test`.

## Targets (proposed, RF-012)

| Metric | Target | Where measured |
|---|---:|---|
| Extra renderers per disabled integration | 0 | by construction (no integration added creates a page) |
| Resident processes per service | 0 | process tree in the benchmark |
| Polling without consumers | 0 by Sydora | fixture request counters (page-made polls are the page's) |
| Incremental RAM of idle registries | ≤ 5 MB together | static tables; see results |
| Local commands p95 | ≤ 50 ms | `--profile-history-test` |
| Switch to a loaded tab p95 | ≤ 100 ms | NOT RUN here |
| Unauthorized identity crossings | 0 | `--profile-history-test` |
| Interruptions of protected work caused by sleeping | 0 | `--profile-history-test` (protection), benchmark continuity |

## Results

Filled from real runs only; see the sections below for conditions.

### Conditions

Apple M3 Pro (11 cores, 18 GB), macOS 26.6, Swift 6.2.3, debug builds
(`App/build.sh`), Sydora's engine Chromium 158.0.8127.91, Google Chrome
158.0.8127.108 with a throwaway profile. Other agent sessions shared the
Mac: load average 3–9 during the final rounds, and macOS reported a
memory-pressure *warning* (level 2) for at least part of them. Numbers
from a shared Mac are indicative; none of them changes a budget's target.

Base is `main` with the resource governor and the privacy work
(85e8f01); candidate is the same commit with this change. Rounds
alternate base, candidate, Chrome.

### Command bar keystroke (local work, suggestions off)

`selftest.sh --profile-history-test`, 2 synthetic profiles × 20 000
pages, 240 keystrokes per sample:

| Sample | p50 | p95 | p99 |
|---|---|---|---|
| 1 | 0.7 ms | 11.2 ms | 20.7 ms |
| 2 | 0.5 ms | 7.7 ms | 13.6 ms |
| 3 | 0.5 ms | 10.1 ms | 19.7 ms |
| **Median** | **0.5 ms** | **10.1 ms** | **19.7 ms** |

Target p95 ≤ 50 ms: met in every sample. (A sample before the merge:
p95 11.8 ms; one during `egress-check.sh`: p95 8.9 ms.)

### Developer fixture (n = 3)

`devplatform-bench.sh <app> developer 1`, 13 tabs (issues with a sync
WebSocket, two streaming chats, canvas, consoles polling every 15 s, a
live log tail, three WebSocket terminals), settle 30 s, idle 60 s.

| Target | Total MB (runs) | Median | Renderer procs | Idle CPU % (median) | Idle requests / polls | Pages at the end |
|---|---|---|---|---|---|---|
| Sydora base | 527, 571, 559 | 559 | 16 | 3.7 | 18 / 18 (one run 17) | 13 of 13 in their working state |
| Sydora candidate | 558, 514, 548 | 548 | 16 | 3.5 | 18 / 18 | 13 of 13 in their working state |
| Chrome | 672, 130, 695 | — | 0–17 | — | 0–12 | not observable: tabs discarded |

Reading:

- Candidate vs base: −11 MB median (−2 %), inside both spreads (44 MB
  each, mostly the GPU process: 76–129 MB). Same renderer count, same
  requests and polls while idle, same page states. This change adds no
  process, renderer, timer or request; idle CPU differs by 0.2 points
  on a shared Mac. **No regression measured.**
- One candidate run did not start ("Opening in existing browser
  session": the previous run's helpers still held the self-test data
  folder); it was rerun. The script now waits for the whole process tree
  before the next run.
- **Chrome is not a valid comparison in these runs.** Under the memory
  pressure warning it discarded the fixture tabs after they loaded: one
  run ended with no renderer at all, WebSocket sessions and streams
  closed, and DevTools listed no page. That is Chrome's design under
  pressure, not a fault of the fixture; a fair comparison needs a Mac at
  normal pressure. The script now records the pressure level in every
  row.

### Not run

- Real services (every real row of the matrix): no authorized test
  accounts were available.
- Loaded-tab switch p95 ≤ 100 ms and suspend/restore cost for this
  workload: covered by the resource governor's own benchmark
  (`sydora/docs/BENCHMARKS.md`), not repeated here.
- Long sessions (hours): not run for this change.
- Energy: `top`'s power column is recorded per row but is too noisy on a
  shared Mac to compare (0.7–2.7 for the same build).
