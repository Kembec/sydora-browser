# The Sydora layer

Sydora is [OpenArch](https://github.com/dpfaffenbauer/OpenArch) (MIT, © its
authors; see `LICENSE`) with a developer focus, under its own name, data
folders, signing and update channel. This folder holds what Sydora adds;
the root [README](../README.md) is the user-facing one.

Guiding rule: continuity first, then independence, then evolution.

## What lives where

| Layer | Where | Who changes it |
|---|---|---|
| OpenArch (upstream) | everything outside `sydora/`, `README.md`, `CONTRIBUTING.md`, `CLAUDE.md`, `AGENTS.md` and `.github/workflows/sydora-*.yml`; mirrored unchanged on branch `upstream-main` | upstream; brought in with `sydora/scripts/sync-upstream.sh` |
| Sydora changes | small, marked commits on `main` above `upstream-main` (`git log upstream-main..main`) plus `sydora/` | this repo |
| Chromium patches | `engine/chromium/` (OpenArch's layer); Sydora adds none | upstream; built into the engine |
| Engine binary | `Vendor/engine/Chromium.app`, fetched by `sydora/scripts/fetch-engine.sh`, pinned by SHA-256 in `sydora/engine.lock` | re-pinned on purpose only |
| Personal forks | not here: a fork's own repository, with `sydora/identity.local.env` | its owner ([PUBLIC-PRIVATE.md](docs/PUBLIC-PRIVATE.md)) |

Code changes outside `sydora/` stay minimal so upstream merges stay easy:

- `App/Sources/OpenArch/Brand.swift` reads the product's identity from
  Info.plist; the places that named "OpenArch" read it from there (data
  folder, keychain item, notifications, drag types, menus, About, crash
  reports, URLs). An unmodified upstream build still says OpenArch.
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

| | Sydora (public default) | OpenArch | Arc |
|---|---|---|---|
| Bundle id | `dev.sydora.browser` | `dev.openarch.browser` | `company.thebrowser.Browser` |
| Data | `~/Library/Application Support/Sydora` | `…/OpenArch` | `…/Arc` |
| Keychain item | `Sydora Safe Storage` | `OpenArch Safe Storage` | `Arc Safe Storage` |
| URL scheme | `sydora:` | `openarch:` | `arc:` |
| Signed by | ad hoc, or your `SIGN_IDENTITY` | Developer ID | The Browser Company |
| Updates | `sydora/scripts/update.sh`, by hand | in-app, OpenArch's GitHub | Sparkle |

They can be installed and run side by side.

Turned off in Sydora (Info.plist keys from `brand.env`): OpenArch's remote
feature switches (`SydoraFeatureSwitchesURL=off`) and its in-app updater
(`SydoraUpdates=external`). There is no telemetry in OpenArch. Still used, by
choice: Chromium's component updater (Safe Browsing lists, CRLSets, Widevine),
and the link-sharing relay `share.openarch.app` only when you share a link
from the app ([KNOWN-ISSUES](docs/KNOWN-ISSUES.md)).

## Build

    CONFIG=release App/build.sh          # -> App/build/Sydora.app
    sydora/dev/run.sh                    # debug build, isolated data folder

Needs Xcode 26 and `gh` (logged in) or network access to GitHub for the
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

Integrity: `manifest.json` (version, build, commit, upstream commit, engine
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

## Upstream and Chromium

    sydora/scripts/check-upstream.sh      # new OpenArch commits / engine / Chrome stable / CVEs
    sydora/scripts/sync-upstream.sh       # merge upstream on sync/upstream-<sha>, build, self-test

The workflow `sydora-watch.yml` runs the check daily and opens one issue
"Upstream watch". Nothing is merged automatically: review the branch
(especially files Sydora also changed, which the script lists), push, open a
PR (CI builds it), merge, release.

New engine: when upstream publishes `engine-<version>-<key>` for the commit
you merged, update `sydora/engine.lock` (tag, version, archive, SHA-256 from
the release's `.sha256`, after checking it was built by OpenArch's CI from
that commit — the release notes link the run), mirror it to this repo's
releases (`gh release create <tag> --repo "$REPOSITORY" <zip> <zip>.sha256`),
build, test, release. Building the engine yourself: [ENGINE.md](docs/ENGINE.md).

## CI

- `sydora-ci.yml`: lint and leak check on every push; macOS ad-hoc build +
  self-tests on PRs and by hand (`gh workflow run sydora-ci.yml`).
- `sydora-watch.yml`: daily upstream/Chromium/CVE check.
- OpenArch's own workflows are disabled in this repository
  (`gh workflow disable`): they need OpenArch's secrets and publish OpenArch.

## Tools

See the root README's *Developer tools*. Arc-specific:

- `sydora/tools/backup-arc.sh`: hot, consistent, checksummed backup of Arc's
  data to `~/Backups/Arc/` (read-only on Arc's folder).
- `sydora/tools/arc_reconcile.py`: Arc → Sydora reconciliation report per
  profile and category, written to `~/Backups/Arc/` (mode 600); prints counts.

Docs: [MIGRATION](docs/MIGRATION.md), [ENGINE](docs/ENGINE.md),
[KNOWN-ISSUES](docs/KNOWN-ISSUES.md), [PERFORMANCE](docs/PERFORMANCE.md),
[PUBLIC-PRIVATE](docs/PUBLIC-PRIVATE.md).
