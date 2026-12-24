# The Sydora layer

Sydora is its own browser for developers, with its own name, data
folders, signing, update channel and Chromium engine. It started from
MIT-licensed code (see `LICENSE` and `NOTICE`) and does not track it.
This folder holds Sydora's tooling and docs; the root
[README](../README.md) is the user-facing one.

## What lives where

| Layer | Where | Who changes it |
|---|---|---|
| The app | `App/`, `Shared/`, `iOS/`, `relay/` | this repo |
| Sydora's tooling and docs | `sydora/`, `.github/workflows/sydora-*.yml` | this repo |
| Chromium layer | `engine/chromium/` (layer, hooks, `apply.sh`) and the Chrome version in `engine/chromium/VERSION` | this repo, through the [Chromium update protocol](docs/ENGINE.md) |
| Engine binary | `Vendor/engine/Chromium.app`, fetched by `sydora/scripts/fetch-engine.sh` from this repo's `engine-*` releases, pinned by SHA-256 in `sydora/engine.lock` | re-pinned only through the protocol |
| Personal forks | not here: a fork's own repository, with `sydora/identity.local.env` | its owner ([PUBLIC-PRIVATE.md](docs/PUBLIC-PRIVATE.md)) |

Notes on the code:

- Source folders, symbols and variables carry Sydora's names
  (`App/Sources/Sydora`, `SYDORA_*`). The bridge's Objective-C classes keep
  the `OAC*` prefix the pinned engine exports; renaming them needs a new
  engine build.
- `App/Sources/Sydora/Brand.swift` reads the product's identity from
  Info.plist (data folder, keychain item, notifications, drag types, menus,
  About, crash reports, URLs).
- `App/build.sh` takes the identity as variables (`sydora/brand.env`, which
  reads `sydora/identity.env`) and passes `SWIFT_EXTRA_ARGS` to `swift build`.
- The Arc importer brings every Arc profile, the archive, and re-imports
  safely ([MIGRATION.md](docs/MIGRATION.md)).
- Performance: history index, favicon cache, library saves, memory pressure
  ([PERFORMANCE.md](docs/PERFORMANCE.md)).
- Two Swift 6.2 type-check fixes (`SidebarView`, `CommandBar`).

## Identity

Defaults in [`identity.env`](identity.env); override in
`identity.local.env` (git-ignored).

| | Sydora (public default) | Arc |
|---|---|---|
| Bundle id | `dev.sydora.browser` | `company.thebrowser.Browser` |
| Data | `~/Library/Application Support/Sydora` | `…/Arc` |
| Keychain item | `Sydora Safe Storage` | `Arc Safe Storage` |
| URL scheme | `sydora:` | `arc:` |
| Signed by | ad hoc, or your `SIGN_IDENTITY` | The Browser Company |
| Updates | `sydora/scripts/update.sh`, by hand | Sparkle |

Other browsers with their own bundle id can be installed side by side.

Turned off in Sydora (Info.plist keys from `brand.env`): the inherited remote
feature switches (`SydoraFeatureSwitchesURL=off`) and in-app updater
(`SydoraUpdates=external`). No telemetry. Still used, by choice: Chromium's
component updater (Safe Browsing lists, CRLSets, Widevine), and the
link-sharing relay `shtrl.ink` (Kembec's link shortener) only when you share a link from the app
([KNOWN-ISSUES](docs/KNOWN-ISSUES.md)).

## Build

    CONFIG=release App/build.sh          # -> App/build/Sydora.app
    sydora/dev/run.sh                    # debug build, isolated data folder

Needs Xcode 26.6 or later (Swift 6.3), Rust (<https://rustup.rs>) and `gh` (logged in) or network access to GitHub for the
engine. Signs with `SIGN_IDENTITY` from your identity (empty: ad hoc — an
ad-hoc build uses Chromium's mock keychain, so its data is not protected by
your keychain).

## Release, install, update, roll back

    sydora/scripts/release.sh --dry-run   # build from a clean worktree of the tag, self-test, sign; no publish
    sydora/scripts/release.sh             # same, then push tag sydora-vX.Y.Z and the GitHub release
    sydora/scripts/update.sh install-local App/build/Sydora.app
    sydora/scripts/update.sh check        # newest signed release vs. installed
    sydora/scripts/update.sh install      # download, verify, install, health-check, auto-rollback
    sydora/scripts/update.sh rollback [--with-data]
    sydora/scripts/update.sh status

Integrity: `manifest.json` (version, build, commit, engine
tag + SHA-256, zip SHA-256 + size) is signed with the release key
`~/.config/sydora/release_ed25519` (Ed25519, `ssh-keygen -Y`, namespace
`sydora-release`; never committed). Create one with

    mkdir -p ~/.config/sydora && ssh-keygen -t ed25519 -N '' -C sydora-release -f ~/.config/sydora/release_ed25519
    echo "sydora-release $(cat ~/.config/sydora/release_ed25519.pub)" > ~/.config/sydora/allowed_signers

The updater trusts only the public key in `~/.config/sydora/allowed_signers`
— a local copy, so neither the repo nor the network can swap it — then
checks SHA-256, size, the code signature (bundle id, team if `TEAM_ID` is
set, build number) and refuses downgrades. Before replacing anything it
keeps the previous app and an APFS clone of the data folder (last 3) in
`~/Library/Application Support/<NAME> Rollback`.

Bump `sydora/VERSION` for every release; the build number is the commit count.

## Chromium

    sydora/scripts/check-chromium-security.sh   # security fixes the pinned engine lacks, and their deadlines

Sydora owns its engine: the layer in `engine/chromium/`, the Chrome version
in `engine/chromium/VERSION`, and the `engine-*` releases of this repository.
Every Chrome update follows the [Chromium update protocol](docs/ENGINE.md):
detect, classify (patch or major, CVE severity), branch, build the engine,
fix the layer if needed, publish, pin, verify, release. The workflow
`sydora-security-watch.yml` runs the check every 6 hours and keeps one
issue "Engine security skew" open while a target is breached
([ENGINE-SECURITY.md](docs/ENGINE-SECURITY.md)).

## CI

- `sydora-ci.yml`: lint and leak check on every push; macOS ad-hoc build +
  self-tests on PRs and by hand (`gh workflow run sydora-ci.yml`).
- `sydora-security-watch.yml`: every 6 hours, the engine's security skew
  against Chrome stable and the update targets.
- `chromium-engine.yml`: builds the engine on GitHub's Macs (free on this
  public repository) and publishes it as `engine-<version>-<key>`; started
  by hand or by a pull request that changes the layer.
- Disabled (`gh workflow disable`), inherited and not used: `build.yml`,
  `update-chromium-engine.yml`, `security-release.yml`, `docs.yml`, `ios.yml`,
  `relay.yml`. They expect another project's secrets, app and release flow.

## Tools

See the root README's *Developer tools*. Arc-specific:

- `sydora/tools/backup-arc.sh`: hot, consistent, checksummed backup of Arc's
  data to `~/Backups/Arc/` (read-only on Arc's folder).
- `sydora/tools/arc_reconcile.py`: Arc → Sydora reconciliation report per
  profile and category, written to `~/Backups/Arc/` (mode 600); prints counts.

Docs: [MIGRATION](docs/MIGRATION.md), [ENGINE](docs/ENGINE.md),
[KNOWN-ISSUES](docs/KNOWN-ISSUES.md), [PERFORMANCE](docs/PERFORMANCE.md),
[PUBLIC-PRIVATE](docs/PUBLIC-PRIVATE.md).
