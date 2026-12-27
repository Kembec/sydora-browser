# Sydora — instructions for coding agents

This is the **public** Sydora repository: a developer-focused macOS browser
on its own Chromium engine (MIT; it started from MIT-licensed code, which
it does not track). Anyone can read and build it. Read `README.md`,
`sydora/README.md` and `sydora/docs/PUBLIC-PRIVATE.md` before larger work.

## Hard rules (public repository)

1. **No personal data, ever.** No emails, names of people or employers,
   Apple team/certificate ids, signing identities, bundle ids of personal
   builds, home paths (`/Users/<name>/…`), profile names, browsing data,
   keys or tokens — in code, docs, tests, commit messages or PR text.
   Examples use `you@example.com`, `/Users/someone`, `com.example.sydora`.
2. **Identity is data**: read it from `sydora/identity.env`; never hard-code
   a name, bundle id, team or repository in scripts. Personal values belong
   in `sydora/identity.local.env`, which is git-ignored here.
3. **Run `sydora/dev/check-public.sh` before every commit and push**; it must
   print `clean`. Never bypass the pre-push hook.
4. **No upstream.** Sydora takes nothing from the repository or releases
   of the code it started from; its authors are named only where the MIT
   license requires it (`LICENSE`). Engine binaries come only from this
   repository's `engine-*` releases.
5. **Never touch everyday data**: run development builds with
   `sydora/dev/run.sh` (isolated data folder) and tests with
   `sydora/dev/selftest.sh`. Do not open, copy or modify
   `~/Library/Application Support/<NAME>` of an installed build, Arc's
   folder, or the keychain items, unless the user asks for that exact thing.
6. Secrets (`~/.config/sydora/release_ed25519`, certificates) are never read
   into the conversation, copied or committed.
7. **Publishing and installing go through the distribution guards**
   (`sydora/scripts/lib/distribution.sh`). Never bypass or weaken them;
   a change to release, update or engine scripts keeps
   `sydora/tests/distribution-guard.test.sh` passing and adds a negative
   test for any new target.
8. **Security and privacy are contracts.** The canonical standard is
   `sydora/security/STANDARD.md` (controls in `controls.json`, threats in
   `THREAT-MODEL.md`); don't restate it elsewhere, link it. A change keeps
   `sydora/scripts/check-security-standard.sh` and
   `swift test --package-path sydora/security` passing, registers any new
   Chromium switch, extension privilege, local endpoint or executable
   dependency there with its control, and never weakens a control to make a
   test pass. Vulnerability details go only to the private channel in
   `SECURITY.md`.

## Working here

- Layout: `App/` (Swift/AppKit/SwiftUI on Chrome's framework),
  `engine/chromium/` (Sydora's Chromium layer and Chrome version),
  `sydora/` (identity, engine pin, release, dev tools, docs). Source
  folders and symbols carry Sydora's names; the bridge's Objective-C
  classes keep the `OAC` prefix the pinned engine exports (renaming them
  needs a new engine build).
- Build: `App/build.sh` (debug) or `CONFIG=release App/build.sh`. Needs
  Swift 6.3 or later; older toolchains are refused
  (`sydora/docs/KNOWN-ISSUES.md`).
- Verify: `sydora/dev/selftest.sh --import-test` must end `DONE failures=0`;
  the full `sydora/dev/selftest.sh` has a few focus-dependent checks that
  fail on a busy Mac (documented in KNOWN-ISSUES).
- **Performance is a feature.** Every change that adds background work, a
  cache, a timer, an observer, a process or a network call follows
  `sydora/docs/PERFORMANCE-CONSTITUTION.md` (the canonical rules, the
  integration contract in `sydora/perf/budgets.json`, the regression gate).
  Measure before and after; numbers go in the commit and
  `sydora/docs/PERFORMANCE.md`. The main thread must not run SQLite scans,
  JSON encoding of the library, image encoding or disk writes on hot paths
  (typing, tab switches, page events).
- **Rust first.** Work that scans, matches, ranks, parses or stores goes
  into `sydora/core` (Rust), behind its C interface; Swift draws. What
  belongs where, the rules and the order of what moves next:
  `sydora/docs/RUST.md`. Building needs Cargo.
- **Privacy comes first.** Every change that sends data off the Mac, reads
  an identity, or adds a request the browser makes by itself follows
  `sydora/docs/PRIVACY-CONSTITUTION.md` (priorities, invariants, the egress
  registry `sydora/security/egress.json`, the privacy gate
  `sydora/dev/privacy-gate.sh`). Requests go through `ChromiumFetch` with
  an explicit identity; a new host is registered with its purpose in the
  same change. Never use real accounts or the everyday profile as test
  data.
- Commits: Conventional Commits (`feat:`, `fix:`, `perf:`, `docs:`, `chore:`),
  author `Kembec <121464889+Kembec@users.noreply.github.com>` (set in this
  clone's git config; never a personal email).
- Chromium updates: only through the protocol in `sydora/docs/ENGINE.md`
  (detect, classify, branch, build, fix the layer, publish, pin, verify,
  release). Never pin an engine that is not in this repository's releases.
- Experience: follow `sydora/docs/EXPERIENCE.md` (principles, motion tokens
  in `UI/Motion.swift`, budgets). UI changes keep `sydora/dev/selftest.sh
  --ux-test` passing and compare `sydora/dev/ux-bench.sh` before and after;
  no permanent animation, timer or display link without a budget.
- Interaction: Sydora's own controls follow `sydora/docs/INTERACTION.md`
  (the control contract in `UI/Interaction.swift`: states, hit areas,
  VoiceOver names, destructive and asynchronous actions). Control changes
  keep `sydora/dev/selftest.sh --interaction-test` passing.
- UI strings are German source strings with translations in
  `App/Resources/*.lproj/Localizable.strings` (the inherited convention);
  add every new string to all five.
