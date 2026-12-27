<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="sydora/brand/svg/sydora-browser-dark.svg">
    <img alt="Sydora Browser" src="sydora/brand/svg/sydora-browser-light.svg" width="420">
  </picture>
</p>

# Sydora

**A browser for developers.** Sydora is an open-source, Chromium-based
browser for macOS with an Arc-style workspace: spaces with their own
profiles, pinned folders, a command bar, split view. It is built for people
who spend the day in GitHub, docs, dashboards, localhost and an AI agent.

Sydora builds and maintains its own Chromium engine, ships through a
reproducible, signed release pipeline, and does not phone home. It started
from MIT-licensed code; see [LICENSE](LICENSE) and [NOTICE](NOTICE).

> Status: early, used daily. Apple silicon, macOS 15 or later.

**The browser for builders in the AI era. Resources follow work, not tabs.**

| Pillar | Means | Today |
|---|---|---|
| **Resource-aware** | How many tabs and spaces you keep does not decide how much memory Sydora holds. | The [resource governor](sydora/docs/RESOURCE-GOVERNOR.md): a memory budget from your Mac, frozen and hibernated background pages, protection of unsaved work, calls and media, a bounded load queue. Measured with a [reproducible benchmark](sydora/docs/BENCHMARKS.md). |
| **Agent-native** | People and agents share one coordinated browser. | Agent tools hold the pages they work on (leases), so nothing is frozen or put to sleep under them; AI control over the DevTools protocol; Claude Code chats in the sidebar. |
| **Developer-native** | The browser understands development contexts. | Spaces with their own profiles, live folders for pull requests, DevTools, keyboard first. |
| **Local-first** | Control, privacy, independence. | No telemetry, no account; every resource decision is made on your Mac by deterministic rules. |

## Why developers

| | |
|---|---|
| **Real Chrome** | Chrome's own framework (158), Chrome extensions with popups and side panels, DevTools, Chromium's sandbox. What you test is what your users run. |
| **Agent-native** | *AI control* opens Chrome's DevTools protocol on `127.0.0.1` so Claude Code, Playwright or Puppeteer drive your real, signed-in tabs. Agent chats run Claude Code in the sidebar on your own login: no API key. |
| **One space per context** | A space per client or project, each with its own profile (cookies, logins, extensions): two GitHub or AWS accounts side by side, no container extensions. Tabs can carry their own profile too. |
| **Live folders** | A pinned folder that follows GitHub's pull requests and keeps the tabs in sync. |
| **Keyboard first** | Command bar (⌘T) over tabs, history, commands and your Claude Code skills; Arc's shortcuts; up to four tabs in a split. |
| **Local and quiet** | No telemetry, no account. Remote feature switches and the in-app updater are off; updates are signed releases you install with one script, with automatic rollback. |
| **Fast** | History search, favicon cache, library saves and memory pressure tuned for long-running sessions with hundreds of tabs (see [Performance](sydora/docs/PERFORMANCE.md)); background pages governed by a memory budget ([resource governor](sydora/docs/RESOURCE-GOVERNOR.md)). |
| **Comes from Arc** | Imports every Arc profile, spaces, pinned folders, splits, archive, and on request logins, cookies, history and extensions. Chrome, Edge, Brave, Firefox and Safari too. |

## Quick start

```sh
git clone https://github.com/Kembec/sydora-browser.git && cd sydora-browser
sydora/dev/doctor.sh             # checks Xcode, gh, disk, the engine pin
sydora/dev/run.sh                # builds and runs with an isolated data folder
sydora/dev/selftest.sh           # the automated self-test, summarised
```

`App/build.sh` builds `App/build/Sydora.app` (ad hoc signed by default).
The engine is fetched once and verified against the SHA-256 pinned in
[`sydora/engine.lock`](sydora/engine.lock).

Requirements: Xcode 26.6 or later (Swift 6.3 or later), Rust (<https://rustup.rs>), Apple silicon, ~2 GB free for the build
and the engine. `gh` is optional (faster engine download).

## Make it yours

Everything that identifies a build lives in
[`sydora/identity.env`](sydora/identity.env): name, bundle id, URL scheme,
release repository, signing identity, Apple team. Put your values in
`sydora/identity.local.env` (git-ignored; start from
[`identity.local.env.example`](sydora/identity.local.env.example)) and build:
you get your own app, data folder and keychain item, side by side with any
other Sydora build.

Keeping a personal fork with your own signing and tools, and pulling this
repository's changes into it, is described in
[sydora/docs/PUBLIC-PRIVATE.md](sydora/docs/PUBLIC-PRIVATE.md).

## Developer tools

| Tool | What it does |
|---|---|
| `sydora/dev/doctor.sh` | Toolchain and environment check, with the fix for each problem. |
| `sydora/dev/run.sh [args]` | Build (debug) and run with its own data folder, never your daily profile. `--fresh` starts empty. |
| `sydora/dev/selftest.sh [--import-test …]` | Runs the app's self-test and prints failures; exit code for CI. `--governor-test`: the resource governor. |
| `sydora/dev/gate.sh` | The fast quality gate: every deterministic, focus-free self-test suite (what CI requires). See `sydora/docs/QUALITY.md`. |
| `sydora/dev/check-public.sh` | Scans the tree for secrets and personal data before a push (also in CI). |
| `sydora/dev/install-hooks.sh` | Installs the pre-push hook that runs `check-public.sh`. |
| `sydora/dev/resource-bench.sh` | Resource benchmark in everyday conditions: scenarios of 50–500 tabs in 3–20 spaces; footprint per process type, CPU, swap, latencies (p50/p95/p99) of tab and space switches and restores ([BENCHMARKS.md](sydora/docs/BENCHMARKS.md)). |
| `scripts/memory-bench.sh` | Memory benchmark over a list of sites (Sydora's; background throttling off). |
| `scripts/cdp.py` | Talk to a running Sydora over the DevTools protocol. |
| `sydora/scripts/update.sh` | Install, verify, update and roll back signed releases. |
| `sydora/scripts/check-chromium-security.sh` | Security fixes the pinned engine lacks against Chrome stable for Mac, and their deadlines. |

## Layout

| Path | What |
|---|---|
| `App/` | The browser: Swift/AppKit/SwiftUI on Chrome's own framework |
| `engine/chromium/` | Sydora's layer in Chromium and the Chrome version it builds on; updated through the [Chromium update protocol](sydora/docs/ENGINE.md) |
| `sydora/` | Identity, engine pin, release and update scripts, dev tools, docs |
| `sydora/brand/` | The Kinetic mark: vector masters, icon themes, colors ([brand/README](sydora/brand/README.md)) |
| `Shared/`, `iOS/`, `relay/` | Sharing package, iOS app and share relay (inherited, not maintained yet) |
| `docs/`, `docs-site/`, `website/` | Engine notes and the inherited documentation site (not maintained yet) |

Details: [sydora/README.md](sydora/README.md).

## Contributing

Issues and pull requests are welcome; see [CONTRIBUTING.md](CONTRIBUTING.md).

## License

MIT: see [LICENSE](LICENSE) and [NOTICE](NOTICE), which keep the copyright
and notices of the code Sydora started from and of the projects it
adapts. Sydora is not affiliated with The Browser Company.
