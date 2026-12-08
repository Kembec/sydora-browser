# Sydora

**A browser for developers.** Sydora is an open-source, Chromium-based
browser for macOS with an Arc-style workspace: spaces with their own
profiles, pinned folders, a command bar, split view. It is built for people
who spend the day in GitHub, docs, dashboards, localhost and an AI agent.

It is a fork of [OpenArch](https://github.com/dpfaffenbauer/OpenArch) (MIT).
Sydora keeps OpenArch's code and Chromium engine and adds a developer focus,
performance work, a reproducible release pipeline, and no phoning home.

> Status: early, used daily. Apple silicon, macOS 15 or later.

## Why developers

| | |
|---|---|
| **Real Chrome** | Chrome's own framework (158), Chrome extensions with popups and side panels, DevTools, Chromium's sandbox. What you test is what your users run. |
| **Agent-native** | *AI control* opens Chrome's DevTools protocol on `127.0.0.1` so Claude Code, Playwright or Puppeteer drive your real, signed-in tabs. Agent chats run Claude Code in the sidebar on your own login: no API key. |
| **One space per context** | A space per client or project, each with its own profile (cookies, logins, extensions): two GitHub or AWS accounts side by side, no container extensions. Tabs can carry their own profile too. |
| **Live folders** | A pinned folder that follows GitHub's pull requests and keeps the tabs in sync. |
| **Keyboard first** | Command bar (⌘T) over tabs, history, commands and your Claude Code skills; Arc's shortcuts; up to four tabs in a split. |
| **Local and quiet** | No telemetry, no account. Remote feature switches and the in-app updater are off; updates are signed releases you install with one script, with automatic rollback. |
| **Fast** | History search, favicon cache, library saves and memory pressure tuned for long-running sessions with hundreds of tabs (see [Performance](sydora/docs/PERFORMANCE.md)). |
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

Requirements: Xcode 26 (Swift 6), Apple silicon, ~2 GB free for the build
and the engine. `gh` is optional (faster engine download).

## Make it yours

Everything that identifies a build lives in
[`sydora/identity.env`](sydora/identity.env): name, bundle id, URL scheme,
release repository, signing identity, Apple team. Put your values in
`sydora/identity.local.env` (git-ignored; start from
[`identity.local.env.example`](sydora/identity.local.env.example)) and build:
you get your own app, data folder and keychain item, side by side with any
other Sydora or OpenArch.

Keeping a personal fork with your own signing and tools, and pulling this
repository's changes into it, is described in
[sydora/docs/PUBLIC-PRIVATE.md](sydora/docs/PUBLIC-PRIVATE.md).

## Developer tools

| Tool | What it does |
|---|---|
| `sydora/dev/doctor.sh` | Toolchain and environment check, with the fix for each problem. |
| `sydora/dev/run.sh [args]` | Build (debug) and run with its own data folder, never your daily profile. `--fresh` starts empty. |
| `sydora/dev/selftest.sh [--import-test …]` | Runs the app's self-test and prints failures; exit code for CI. |
| `sydora/dev/check-public.sh` | Scans the tree for secrets and personal data before a push (also in CI). |
| `sydora/dev/install-hooks.sh` | Installs the pre-push hook that runs `check-public.sh`. |
| `scripts/memory-bench.sh` | Memory benchmark over a list of sites. |
| `scripts/cdp.py` | Talk to a running Sydora over the DevTools protocol. |
| `sydora/scripts/update.sh` | Install, verify, update and roll back signed releases. |
| `sydora/scripts/check-upstream.sh` | New OpenArch commits, engines, Chrome releases and CVEs. |

## Layout

| Path | What |
|---|---|
| `App/` | The browser: Swift/AppKit/SwiftUI on Chrome's own framework (from OpenArch) |
| `engine/chromium/` | OpenArch's layer in Chromium; built into the engine |
| `sydora/` | Everything Sydora adds: identity, engine pin, release and update scripts, dev tools, docs |
| `Shared/`, `iOS/`, `relay/` | OpenArch's sharing package, iOS app and share relay (kept unchanged) |
| `docs/`, `docs-site/`, `website/` | OpenArch's documentation and site (see [docs.openarch.app](https://docs.openarch.app)) |

Code outside `sydora/` is OpenArch's, changed in small, marked commits so
upstream merges stay easy. Details: [sydora/README.md](sydora/README.md).

## Contributing

Issues and pull requests are welcome; see [CONTRIBUTING.md](CONTRIBUTING.md).
Changes that belong in OpenArch itself are better sent upstream.

## License

MIT, as OpenArch: see [LICENSE](LICENSE) and [NOTICE](NOTICE). Sydora is not
affiliated with The Browser Company or with OpenArch's authors.
