# Experience

How Sydora should feel, and how we check it. Short on purpose: each rule
here is applied in code and measured by `sydora/dev/ux-bench.sh` or checked
by `sydora/dev/selftest.sh --ux-test`.

## Principles

- **Immediate response.** Every input changes something on screen in the
  next frame the main thread can serve. Work that cannot finish in that
  frame shows that it started (a row highlight, a progress line).
- **Spatial continuity.** Movement says where things came from and went:
  a space slides in from the side the fingers came from, a panel from its
  edge. Nothing moves only to decorate.
- **Interruptible interaction.** A new intent replaces the value being
  animated. No transition is queued behind another; a cancelled gesture
  is undone, never completed.
- **State continuity.** Focus, selection, scroll and the active tab of
  each space are kept across switches.
- **Predictability.** Equivalent inputs (trackpad, mouse, keyboard) end in
  the same state.
- **Progressive readiness.** "Shown" and "ready" are different states: a
  tab waking from sleep looks asleep (dimmed icon) until its page has
  loaded; an old picture of a page is never presented as the page.
- **Quiet intelligence.** Agents and developer tools report in place
  (rows, marks), without animation loops or toasts for routine events.
- **Resource efficiency by design.** No permanent animation, timer or
  display link without a function and a budget. UI cost follows what is
  visible and what changed, not the size of the library.
- **Native first.** SwiftUI, AppKit, Core Animation and Chromium's own
  mechanisms before new abstractions or dependencies.

## Motion

`App/Sources/Sydora/UI/Motion.swift` holds the tokens; use them instead
of literal durations.

| Token | Duration | Moves | Use |
|---|---:|---|---|
| `selection` | 100 ms | no | a row's highlight following the selection |
| `hover` | 120 ms | no | hover highlights, small buttons appearing |
| `popover` | 160 ms | yes | popovers, menus, the floating sidebar |
| `sidebar` | 200 ms | yes | the sidebar sliding, folders opening |
| `workspace` | 260 ms | yes | a space giving way to another (spring) |
| `spaceChange` | 200 ms | no | a space's colors, sidebar and page fading into the next's; a waking tab's page over its picture |
| `progress` | 250 ms | no | progress filling, a status fading |

With Reduce Motion, tokens that move apply at once (fades stay). Tab
switches are not animated at all: they are frequent, and the content
changing is the feedback. Space switches, by any input, are
(`Browser/PageReveal.swift`): the window fades from one space to the next
(`spaceChange`, a Core Animation transition; nothing per frame on the main
thread), the sidebar comes in 36 pt from the side of the space it shows
(the next from the right, the one before from the left; a swipe's 70 pt),
and the page left stays under the arriving one until it has faded in, so
no empty area shows. A tab waking from sleep shows its last picture at
once, and its live page takes its place with a fade once loaded (at most
1.2 s). None of it delays the first frame of the new space. Only a page's
own window is ever faded (a WebKit page's); a Chromium page is a view in
Sydora's window and fades with it. Fading Sydora's window itself made
everything blink, and once left it invisible (2026-12-09).

## Budgets

| Indicator | Target |
|---|---:|
| First visual response, p95 | ≤ 50 ms |
| Resident tab switch, p95 | ≤ 100 ms |
| Frame at 60 / 120 Hz | 16.67 / 8.33 ms (the whole frame, not app code only) |
| Space switches from cancelled gestures | 0 |
| Stale results after rapid switches | 0 |
| Sidebar rows re-rendered by a tab switch | the rows that changed (2), not all |
| Idle main-process CPU with 1,000 registered tabs | no increase over baseline |

Never judge a change by a mean: compare p50, p95 and max, and the number
of frames over budget.

## Measuring

`sydora/dev/ux-bench.sh` builds synthetic libraries of 100, 500 and 1,000
registered tabs (only three pages resident, all from `data:` URLs, so the
network and web sites never count) in the self-test's own data folder, and
writes `ux-bench.json` with the machine, display rate, build configuration,
load average and commit. It measures, per size:

- the main thread's time for an action, and the time to the next display
  refresh after it (`visual_ms`: what Sydora adds before the screen can
  change);
- resident switches, rapid A→B→C, space switches, folder toggles, a new
  page and a sleeping tab to first frame and to loaded (`interactive_ms`);
- SwiftUI body evaluations of the sidebar's views per action;
- frame intervals and hitches (> 1.5 frames) during the swipe spring;
- tab-switcher picture time and decoded size;
- 5 s of idle: CPU of the app and its Chromium helpers, wake-ups, memory.

GPU time and energy at the device level need `powermetrics` (root) or
Instruments; they are not part of the automated run. Compare runs of the
same build configuration only (with Swift 6.2 a release build may fall back
to debug, `KNOWN-ISSUES.md`), on an idle machine: the report records the
load average for that reason.

Results: `sydora/docs/PERFORMANCE.md`, section "Experience".

How each control behaves (states, hit areas, VoiceOver, confirmations) is
in [INTERACTION.md](INTERACTION.md).
