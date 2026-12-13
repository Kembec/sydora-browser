# Interaction constitution

> **Every control is understood before it is used, answers at once, and
> never claims a result it has not seen.**

How Sydora's own controls behave: buttons, rows, tiles, dialogs and
popovers in the sidebar, Peek, Split View, the Command Bar, Settings and
the Site Control Center. Web pages are not covered; Sydora never changes
how a site's controls behave.

This file is about *behaviour*. How things move is in
[EXPERIENCE.md](EXPERIENCE.md) (motion tokens, Reduce Motion). What they may
cost is in [PERFORMANCE-CONSTITUTION.md](PERFORMANCE-CONSTITUTION.md). Rules
marked **[enforced]** are checked by `sydora/dev/selftest.sh
--interaction-test` (a candidate for CI's fast quality gate, `QUALITY.md`);
the others are review rules.

## Principles

| Principle | What it means for a control |
|---|---|
| Predictability | Symbol, tooltip, VoiceOver name and action describe the same thing, and change together (Reload ↔ Stop). **[enforced]** |
| Responsiveness | Hover and pressed states are drawn in the next frame, by the control itself, without waiting for the work. |
| Precision | The clickable area is at least 20 × 20 pt (28 × 28 pt is the reference), even when the symbol is smaller. **[enforced]** |
| Consistency | Equivalent actions behave alike: a press counts on release over the control; dragging out cancels it. |
| Discoverability | Every action reachable by a shortcut is also reachable by a visible control or a menu; the tooltip names the shortcut. |
| Recoverability | Reversible actions run at once (archive, close: ⇧⌘T brings tabs back); destructive ones ask, with the consequences. |
| Accessibility | Mouse, trackpad, keyboard and VoiceOver reach and operate every control: name, role, state and press action. **[enforced]** |
| Trust | "Done" is shown only after the result is confirmed. A failure says what happened and how to retry. **[enforced]** |
| Efficiency | No timer, observer or animation loop per control. Nothing runs while a control is not visible. |

## The control contract (code)

`App/Sources/Sydora/UI/Interaction.swift` is the single source:

- `ControlButtonStyle`: the states of a small control: rest, hover,
  pressed, disabled. Each surface passes its own colours and shape, so
  appearance stays local (sidebar icons, Peek's white bar, the Site Control
  Center's tiles). It is a `Button` style: AppKit's tracking gives
  release-inside activation, cancel on drag-out, keyboard activation and
  VoiceOver's press.
- `Interaction.spokenLabel(_:)`: the VoiceOver name derived from the
  tooltip, without the shortcut ("Neu laden (⌘R)" → "Neu laden").
- `ReloadControl`: symbol and tooltip of Reload/Stop, used by every toolbar
  that has the button.
- `.hitTarget(visual:)`: makes the clickable area at least the minimum; the
  symbol keeps its size and the control's frame grows to the area (on macOS
  a click outside a view's frame does not reach it, whatever its content
  shape says; a real-pointer run caught this).
- `.accessibleActivation(_:selected:children:action:)`: for views that a
  click activates through a gesture because they are also dragged,
  multi-selected or have a menu (tab rows, favorites). They stay
  gestures; this gives them the button role, name, selection state and
  press action. Never replace such a gesture with a `Button` if that
  breaks drag and drop or ⇧/⌘ selection. Apply it after `.contextMenu`,
  so it names the element the menu creates.
- A `Menu` takes its VoiceOver name from its label: name the label view,
  and make a label of several parts (icon, text, chevron) one element.

New controls use these. A control that needs a behaviour they do not offer
extends them; it does not draw its own hover/pressed logic.

### States

A control supports only the states its function needs:

| State | Contract |
|---|---|
| Normal | Available and recognisable. |
| Hover | Highlighted at once; nothing moves or changes size. |
| Pressed | Visibly pressed while the button is held, before the work runs. |
| Focused | With keyboard navigation on, the system focus ring; Space activates. |
| Disabled | No hover, no action, dimmed. |
| Selected | Persistent and distinguishable (current space, active tab); exposed as selected to VoiceOver. |
| Loading | The operation is shown in progress; further presses join it instead of starting another. |
| Success | Only after the engine or the system confirmed it. |
| Error | A sentence that says what failed and what to do; the action can be retried. |
| Cancelled | The previous state comes back; nothing half-applied remains. |

No artificial success, spinner or animation for actions that finish at
once.

## Destructive and asynchronous actions

| Kind | Treatment | Example |
|---|---|---|
| Reversible | Runs at once; undo or recovery path named | Closing a tab, archiving (⇧⌘T) |
| Destructive, relevant | Confirmation with the consequences, destructive button marked | Deleting a space (`NSAlert`, `hasDestructiveAction`) |
| Irreversible | Explicit consent naming what is lost | Clearing a site's data (signs you out) |
| Failed | Readable explanation and retry | Site data could not be cleared |
| In progress | Shown; duplicates joined; cancel where the engine allows it | Site data being cleared |

Confirmations use the system's protections: a button marked destructive
(`hasDestructiveAction`, `role: .destructive`) loses the Return key, and
Escape cancels. Verified with real key events on macOS 26
(`--interaction-test`). Never give a destructive button the Return key.
Routine actions get no confirmation.

`SiteDataClearing` is the pattern for an asynchronous action: one request
per identity (profile and origin) at a time, a bounded wait, a result
only after confirmation, and the result shown only for the identity that
asked. A page that moved to another site meanwhile is not reloaded.

## Coverage

Sydora's own surfaces and what is checked where. `--interaction-test` runs
the automatic part; it joins CI's fast quality gate once it has passed
repeatedly on a shared runner (`QUALITY.md`, tier 1 candidates). A
reference Mac runs what needs real focus, the pointer or VoiceOver.

| Surface | Checked automatically (`--interaction-test`) | Reference Mac / manual |
|---|---|---|
| Sidebar top bar | VoiceOver names and roles, Reload ↔ Stop | hover, focus ring |
| Tabs, favorites | role, name, selection, VoiceOver press; speaker: target ≥ 20 pt, press mutes, name follows; favicons: a white and a black icon reach 3:1 on every tile fill (light, dark) or get a plate | hover; a pointer click beside the speaker, drag-out cancel (`--real-pointer`) |
| Pinned section, live folders | a visible New Folder button ≥ 20 pt; sign-in row at 4.5:1 (`--livefolders-test`: signing in refreshes, default names translated) | the live badge |
| Space switcher | one menu button named after the space, opens its menu, name follows a switch | drag reorder |
| Workspace deletion | Return does not delete, Escape cancels (real keys) | — |
| Site Control Center | data clearing: duplicates joined, failure, identity of results | VoiceOver reading |
| Peek | header: buttons named and ≥ 20 pt, site first, "Als Tab öffnen" with words, Close ≥ 24 pt from other actions, header flush with the card, double-click hint, Esc (through the event queue) closes; modes in `--sidebar-test` | gestures |
| Split View | covered by `--sidebar-test` and `--ux-test` | gestures |
| Command Bar, Settings | covered by the full self-test | VoiceOver |
| Floating windows | — | gestures, precision |

Pointer checks run only on the reference Mac: clicks synthesized inside
the app's process (through the window, the event queue or posted to the
process) do not reach SwiftUI's controls, so the self-test does not claim
them. `--interaction-test --real-pointer` sends real HID events (it moves
the pointer and clicks, after checking no other window covers the target)
and runs them; without it they print `SKIP`, never `ok`. It needs an
unlocked screen and the row on screen: it scrolls the row into view and
clicks nothing outside the window, the screen, or while the screen is
locked (macOS then serves no windows to accessibility clients either).

A check over a list fails on an empty list: "every button has a name" with
no buttons found is a failure (the window missing from the accessibility
tree), not a pass.

A surface marked manual is not accepted by inspection: it is run on the
reference Mac, and the result is recorded with the date, macOS and build.

## Performance

The contract adds no per-control timer, observer, task, process or
renderer. Hover is SwiftUI's `onHover` state, scoped to the control.
Accessibility modifiers are evaluated with the view's body and do not
cause extra invalidations. Changes to controls are compared with
`sydora/dev/ux-bench.sh` before and after (EXPERIENCE.md, PERFORMANCE.md).
