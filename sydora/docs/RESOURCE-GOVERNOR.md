# Resource governor

> Resources follow work, not tabs.

How many tabs and spaces Sydora keeps should not decide how much memory it
holds. The resource governor coordinates the pages of every window so that
what is resident follows what is being worked on — by the user and by
agents — within a budget derived from the machine, without losing work.

Status: **delivered** in a first vertical slice (see "What exists" below).
Numbers: [BENCHMARKS.md](BENCHMARKS.md).

## Pieces

| Piece | Where | What |
|---|---|---|
| Policy | `sydora/runtime/` (Swift package `SydoraRuntime`, Foundation only, unit-tested) | Page residency model, memory budget with hysteresis, the deterministic plan, leases, the background-load queue, a byte-bounded LRU, latency percentiles. Same input → same plan; time is always passed in. |
| Governor | `App/Sources/OpenArch/Browser/ResourceGovernor.swift` | Measures the footprint, builds page snapshots from the tabs, runs the policy every 30 s on one coalesced timer (and at once on memory-pressure events); its contract is the `resource-governor` entry of `sydora/perf/budgets.json`, applies the plan, owns leases, the load queue and the picture budget. |
| Hooks | `// Sydora:` lines in `BrowserWindowController`, `AppDelegate`, `BrowserTools`, `TabSwitcher`, `CommandBar` | Show → thaw and count; close → release; space switch → timing and cancellation; background loads → queue; DevTools → lease; agent tools → lease. |
| Tests | `swift test --package-path sydora/runtime`; `sydora/dev/selftest.sh --governor-test` | Policy and data structures; the governor in the real browser (leases, unsaved input, freezing, races, profile isolation, load queue, picture budget). |
| Benchmark | `sydora/dev/resource-bench.sh` + `--resource-bench` | Scenarios developer/power/ai/stress; see BENCHMARKS.md. |

The governor is local and deterministic. No model, no network, no
telemetry decides anything.

## Page lifecycle

| State | Means | How a page gets there | How it leaves |
|---|---|---|---|
| **Active** | Shown in a window | selected | hidden |
| **Warm** | Loaded, running, in the background | hidden; loaded in the background | frozen, hibernated, shown |
| **Frozen** | Loaded; script execution suspended by Chromium (`Page.setWebLifecycleState` = `frozen`, the mechanism Chrome's own tab freezing uses). DOM, JS heap and form contents stay in memory; timers, callbacks and workers pause. The page receives `freeze` and, later, `resume`. | unused in the background for `SydoraFreezeAfterMinutes` (default 30) and unprotected; Chromium pages only | shown, leased (agent, DevTools), probed before hibernation, or a protection appears |
| **Hibernated** | Renderer released. What survives is the tab, its address, title, favicon and **back/forward history** (`PageSession`) — not the page's live state (scroll, JS state, unsent form text). It loads again when shown. Sydora's UI calls it "asleep". | the age rule (the user's "sleep tabs after" setting), memory pressure, or the budget | shown |
| **Cold** | Never loaded in this run: metadata only | launch, import | shown or loaded |

Frozen is not "free": it saves CPU, energy and network, little memory. Only
hibernation releases memory, and it never claims to preserve the page's
live state. A page that cannot be restored completely is therefore never
hibernated while it shows signs of unsaved work (below).

## Protections

A page with any protection is never frozen or hibernated; a frozen page
that gains one is thawed. Protections are independent of residency.

| Protection | Source |
|---|---|
| visible | shown in any window |
| audible, media | sound in the last moments; media playing or in picture-in-picture |
| call, screen share | camera or microphone in use; a call the built-in extension sees; sharing the screen, a window or a tab |
| keep-awake site | pinned tabs and favorites of chat, mail and calendar sites (Settings › Tabs) |
| lease | a temporary claim (next section) |
| loading | the page is still loading or in the load queue |
| unsaved work | probed just before hibernation: the page would ask before leaving (`beforeunload`), **or** a field differs from what the page loaded with (text typed, a box ticked, a file chosen, a focused non-empty `contenteditable`), in the page or a same-origin frame. If the probe gets no answer within 5 s the page is kept. A kept page is not probed again for 10 min, so pages holding work neither take the budget's places nor get thawed every round. |

`beforeunload` alone misses most real cases (sites rarely set it for
drafts), hence the field probe. Known blind spots: state in cross-origin
iframes, canvas/WebGL apps, and in-memory application state that has no
form field; these pages are protected only by the other rules (recency,
budget order, leases).

## Leases

A lease is a temporary claim on a page: acquired with a duration, renewed
by its holder, released explicitly or by expiry, refused beyond 32 per
holder (backpressure), never longer than an hour without renewal.

| Holder | Lease |
|---|---|
| Agent tools (`openarch_tabs` MCP server, page chats) | Every tool call holds the page it works on for 90 s, renewed by each call; released when the chat closes; a crashed or cancelled run's leases simply expire. A frozen page is thawed before the agent reads it (also when the lease is refused), and an agent's use counts as use for the page's recency. The agent's background loads wait their turn in the queue (at most 2 agent loads at once); a tool waits up to 30 s for its page. |
| DevTools opened from Sydora (Developer menu: DevTools, JavaScript console, Inspect element; command bar) | 30 min. Opening DevTools from Chrome's own toolbar menu or the page's context menu is not observed yet. |
| Self-test, benchmark | as needed |

Because leases follow the page, not the space, an agent keeps its page
when the user switches spaces.

## Budget and decisions

Every round the governor measures the physical footprint of Sydora and every
process below it that lives in its bundle (renderers, GPU, network, utility
processes) with `proc_pid_rusage`, and asks the policy for a plan. Processes
started below Sydora from elsewhere (agent runs: `claude`, `node`) are
measured and shown in the status line, but not counted in the budget:
hibernating pages cannot give their memory back.

1. **Age** (Sydora's sleeping tabs, unchanged): unprotected background pages
   unused for the "sleep tabs after" setting (default 120 min) hibernate.
   Under a memory-pressure warning the limit becomes min(15 min, setting);
   under critical pressure 1 min even with sleeping off — as before.
2. **Budget**: above the high-water mark (30 % of physical memory; 20 %
   under warning, 10 % under critical; never below 1 GB) the least valuable
   unprotected pages idle for ≥ 2 min (30 s under critical) hibernate until
   the footprint is expected under the low-water mark (85 % of high), at
   most 4 per round (8 warning, 16 critical); a follow-up round 10 s later
   measures again. Value = recency (halves every 30 min) + frequency of
   use + in a shown space + pinned. A page that woke up is exempt for
   10 min except under critical pressure (no wake/sleep loops). With
   sleeping turned off in Settings, the budget applies only under critical
   pressure.
3. **Freeze**: unprotected Chromium pages unused for 30 min, 8 per round.
   If Chromium does not confirm a freeze the page stays marked frozen, so
   it is thawed before it is shown (thawing a running page is harmless).

Memory pressure has hysteresis: it rises at once and falls one level after
2 min of calm. Under pressure the load queue also narrows (4 → 2 → 1),
and so does it with heat and Low Power Mode (serious heat or Low Power: 2;
critical heat: 1; the strictest signal wins; `LoadLimits`), updated on
macOS's notifications, without polling.

Every action is logged with its reason (`resource governor: 1a2b3c4d
hibernated (over-budget)`), kept in the last 300 events, and shown to
agents in `list_tabs` ("asleep", "frozen").

## Background loads

⌘-click on a folder and agents' loads go through a queue: at most 4 at once
(2 under warning, serious heat or Low Power Mode, 1 under critical pressure or heat), user before agent before bulk before
speculative, duplicates merged, a load that never finishes released after
10 s. A queued load starts in the window that asked for it. A single tab the user asks for loads at once, as before. Leaving a
space drops only its speculative loads; a folder the user asked for keeps
loading. Profiles are resolved when a load starts, from the tab's own
space, so fast switches cannot load a page into another space's profile.

## Tab switcher pictures

A page's first picture is always taken; after that it is pictured again
only when it was shown for at least 0.4 s (⌃Tab through many tabs takes
no new ones), never while frozen. Pictures count against a 128 MB budget of
decoded pixels (about 15 full-height Retina pictures); the least recently
taken go first. Before, every tab kept its picture without a limit.

## Workspace switches

A switch restores the space's interface and its last active tab at once;
other tabs stay as they are (lazy). The switch's main-thread time is
recorded (Sydora Pulse). Speculative preloading (preconnect, prefetch,
prerender of the likely next space) has a queue priority but is **not
enabled**: it has to show a benefit above its memory, CPU, network and
privacy cost in the benchmark first.

## Rollback and intervention

- `defaults write <bundle id> SydoraResourceGovernor -bool NO` (or
  `SYDORA_GOVERNOR=off` in the environment) restores the previous
  behaviour exactly: age-based sleeping, no freezing, no queue, no picture
  budget. Takes effect at the next launch.
- `defaults write <bundle id> SydoraFreezeAfterMinutes -int 0` turns
  freezing off alone.
- Intervene (turn it off and report) if a tab loses typed text, an agent
  loses its page mid-task, a page stays blank after being shown, or the log
  shows the same tab hibernated and woken repeatedly.

## What exists, what is delivered, what is next

| | |
|---|---|
| **Existed before** | Lazy tab loading, sleeping tabs by age, memory-pressure sleeping, back/forward history across sleep (`PageSession`), keep-awake sites, profiles per space, agent tools (MCP), AI control (CDP). All kept. |
| **Delivered here** | The policy package and its tests; the governor (budget from measured footprint, frozen state, leases, unsaved-work probe, load queue, picture budget, pressure hysteresis); agent and DevTools leases; residency in `list_tabs`; the everyday-mode benchmark with scenarios and percentiles; the `--governor-test` suite. |
| **Next** | Move LoadQueue and ByteBudgetLRU into `sydora/integrations` next to RequestGate and BoundedCache (one queue and one cache type, [PERFORMANCE-CONSTITUTION.md](PERFORMANCE-CONSTITUTION.md) rule 9); Observe DevTools opened from Chrome's own menu; a Pulse panel in the UI; Chromium-level discarding (`WebContents::Discard`, keeps more state than closing) if OpenArch's layer exposes it; adaptive prewarm once measured; per-tab cost from the renderer process instead of the average; a 24 h soak run. |
