# The engine and the Chromium update protocol

Sydora's engine is Chrome's own `Chromium Framework.framework`, built from a
Chrome stable tag with Sydora's layer compiled in (`engine/chromium/`: the
layer, its hooks and `apply.sh`; how it works: `docs/chromium-engine.md`).
Sydora owns all of it: the layer, the Chrome version it builds on
(`engine/chromium/VERSION`), the binaries (this repository's `engine-*`
releases) and the pin (`sydora/engine.lock`, by SHA-256). Nothing is taken
from another project's releases.

## The protocol

Every Chrome update goes through these steps, in order. Nothing moves the
pin automatically.

### 1. Detect

`sydora/scripts/check-chromium-security.sh` compares `CHROMIUM_VERSION` in
`engine.lock` with Chrome stable for Mac (Google's VersionHistory API) and
lists every security fix the pin lacks, with its severity, in-the-wild
flag and deadline (Chrome Releases blog); how it computes this is in
[ENGINE-SECURITY.md](ENGINE-SECURITY.md). `sydora-security-watch.yml` runs
it every 6 hours and keeps one open issue "Engine security skew" while a
target is breached (and one "Engine security watch cannot determine
status" if the check itself fails). For a quick look at the CVEs between
two versions: `scripts/chrome-cves.py <from> <to>`.

### 2. Classify

| | Patch (same major: 158.0.x → 158.0.y) | Major (158 → 159) |
|---|---|---|
| Layer | usually applies unchanged | expect hook work in `apply.sh` |
| Engine key | unchanged (`e6e4…` stays) | unchanged unless the layer changes |

Urgency targets, counted from the moment Chrome ships the fix (the most
urgent case that applies wins):

| The pinned engine lacks… | Engine built, pinned and released within |
|---|---|
| a fix Google says is exploited "in the wild" | 24 hours |
| a Critical fix | 48 hours |
| any other security fix (High, Medium, Low, or no severity given) | 72 hours |
| a newer stable milestone, with no security fix | 7 days |

`check-chromium-security.sh` reports each missing fix's class and
deadline, including whether Google says it is exploited in the wild ("an
exploit for CVE-… exists in the wild"); still read the Chrome Releases
post for every update. Any security fix is worth an update, even a patch-only version.

These are targets, not guarantees: a CI build takes a day or more, so 24
and 48 hours are realistic for patch versions (the layer applies
unchanged) or a local build. A major version that needs hook work can miss
them; then say so in the "Engine security skew" issue with the expected
date.

### 3. Branch

In the public repository, from `main`:

    git switch -c engine/chrome-<version> origin/main
    echo <version> > engine/chromium/VERSION

### 4. Build the engine

Either way the result is `Chromium.app` built from that tag with the layer.

- **CI (default)**: `.github/workflows/chromium-engine.yml`, by hand
  (`gh workflow run chromium-engine.yml --ref engine/chrome-<version>`) or
  by pushing a branch that changes the layer. GitHub's macOS runners are
  free on this public repository. It is an official build (ThinLTO, PGO,
  H.264/AAC) split into chained five-hour jobs, a day or more in all, and
  it publishes the pre-release `engine-<version>-<key>` with the zip and
  its `.sha256` on this repository. A lost runner: "Re-run failed jobs".
- **Local (urgent, or to debug the layer)**: needs ~80 GB free (`df -h`;
  `sydora/dev/doctor.sh` warns), Xcode with the Metal Toolchain
  (`xcodebuild -downloadComponent MetalToolchain`), ~1 h sync + ~2.5 h
  build the first time. Run it at low priority (`nice -n 15`).

      export CHROMIUM_DIR=/Volumes/<ssd>/chromium   # default ~/chromium
      nice -n 15 scripts/build-chromium.sh all      # sync, apply layer, gn gen, build
      OPENARCH_ENGINE_APP="$CHROMIUM_DIR/src/out/OpenArch/Chromium.app" App/build.sh

  `OFFICIAL=1` gives the same official build as CI (several hours longer).

### 5. Fix the layer (when `apply` or the build fails)

This is the real maintenance work of a major version. Fix the hooks in
`engine/chromium/apply.sh` / `engine/chromium/hooks` and the layer in
`engine/chromium/openarch` on the same branch, until it applies and builds.
A change there changes the key (`scripts/fetch-chromium-engine.sh --key`),
so the engine is built again for it. Write what Chrome changed under
"Learned" in `docs/chromium-engine.md`.

### 6. Publish

CI publishes by itself. A local build is published by hand:

    cd "$CHROMIUM_DIR/src/out/OpenArch"
    ditto -c -k --sequesterRsrc --keepParent Chromium.app openarch-engine-<version>-macos-arm64.zip
    shasum -a 256 openarch-engine-<version>-macos-arm64.zip > openarch-engine-<version>-macos-arm64.zip.sha256
    TAG="engine-<version>-$(scripts/fetch-chromium-engine.sh --key)"
    gh release create "$TAG" --repo Kembec/sydora-browser --prerelease \
      --title "Engine <version> (built locally from <commit>)" openarch-engine-<version>-macos-arm64.zip*

(The archive keeps its historical `openarch-engine-` prefix until the
build scripts are renamed.)

### 7. Pin

Update `sydora/engine.lock` from the release:

| Key | Value |
|---|---|
| `CHROMIUM_VERSION` | the Chrome version |
| `ENGINE_TAG` | `engine-<version>-<key>` |
| `ENGINE_ARCHIVE` | the zip's name |
| `ENGINE_SHA256` | from the release's `.sha256`, checked against the downloaded zip |
| `ENGINE_BUILT_BY` | `sydora-ci` (with the run's URL in the commit message) or `local:<machine>` |

`sydora/scripts/fetch-engine.sh` downloads only from `ENGINE_REPO` and
refuses any byte that does not match `ENGINE_SHA256`.

### 8. Verify

- `App/build.sh` and `sydora/dev/selftest.sh --import-test`: `DONE failures=0`.
- `codesign -dv` of the extracted `Chromium.app`; `App/build.sh` re-signs it
  with the build's identity.
- `sydora/dev/check-public.sh` prints `clean`.

### 9. Land and release

Pull request (`fix(engine): Chromium <version>`, with the CVE summary in
the description), CI green, merge, then `sydora/scripts/release.sh`. Private forks pick it up
with `git fetch public && git merge public/main`.

## Requirements and options for the build

| | First build | Later builds |
|---|---|---|
| Disk | ~35 GB checkout + ~25–35 GB `out/` → **plan for 80 GB free** | a new tag adds a few GB |
| Time (Apple silicon, Max-class chip) | ~1 h sync + ~2.5 h build (non-official) | minutes after a layer change; ~1 h after a new tag |

When the disk is too small: free space, an external APFS SSD
(`CHROMIUM_DIR`), or CI. A self-hosted runner (a spare Mac with 100 GB)
can run `chromium-engine.yml` with `runner: self-hosted` in one job of
~3–4 h.

## History

The 158 engines pinned before this protocol (`engine-158.0.8127.88-…`,
`engine-158.0.8127.91-…`) were built by the CI of the project Sydora
started from and are kept as copies in this repository's releases, with
the same SHA-256 (`ENGINE_BUILT_BY=openarch-ci`). The first engine Sydora
builds itself replaces them.
