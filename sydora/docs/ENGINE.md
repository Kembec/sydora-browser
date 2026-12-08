# Building the engine (Chromium) without OpenArch's releases

Today Sydora uses OpenArch's prebuilt engine, pinned by SHA-256 in
`sydora/engine.lock` and mirrored to this repo's releases. This is the
procedure to produce it yourself, for when upstream stops publishing, lags
behind a Chrome security release, or you change `engine/chromium`.

The engine is Chrome's own `Chromium Framework.framework` built from a
Chrome stable tag with OpenArch's layer (`engine/chromium/`, see
`docs/chromium-engine.md`). The scripts are upstream's and work unchanged.

## Requirements

| | First build | Later builds |
|---|---|---|
| Disk | ~35 GB checkout + ~25–35 GB `out/` → **plan for 80 GB free** | a new tag adds a few GB |
| Time (Apple silicon, Max-class chip) | ~1 h sync + ~2.5 h build (non-official) | minutes after a layer change; ~1 h after a new tag |
| Tools | Xcode (same as the app), Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`), Python 3 | |

Check `df -h` first (`sydora/dev/doctor.sh` warns below 80 GB). Options when it does not fit: free space / an external APFS SSD (set `CHROMIUM_DIR`), a
self-hosted runner, or the hosted-runner chain below.

## Local build

    export CHROMIUM_DIR=/Volumes/<ssd>/chromium      # default ~/chromium
    echo 159.0.8154.59 > engine/chromium/VERSION      # the Chrome stable tag to build
    scripts/build-chromium.sh all                     # sync, apply layer, gn gen, build
    OPENARCH_ENGINE_APP="$CHROMIUM_DIR/src/out/OpenArch/Chromium.app" CONFIG=release App/build.sh

If `apply` fails, the layer needs rebasing onto the new Chrome
(`engine/chromium/apply.sh` and its patches): this is the real maintenance
work of a new major version. `OFFICIAL=1` gives an official build (ThinLTO,
PGO; several hours longer), which is what OpenArch publishes.

Then pin it for reproducible builds:

    cd "$CHROMIUM_DIR/src/out/OpenArch"
    ditto -c -k --sequesterRsrc --keepParent Chromium.app openarch-engine-<version>-macos-arm64.zip
    shasum -a 256 openarch-engine-<version>-macos-arm64.zip > openarch-engine-<version>-macos-arm64.zip.sha256
    TAG="engine-<version>-$(scripts/fetch-chromium-engine.sh --key)"
    gh release create "$TAG" --repo "$REPOSITORY" --prerelease \
      --title "Engine <version> (built locally from <commit>)" openarch-engine-*.zip*

and update `sydora/engine.lock` (`CHROMIUM_VERSION`, `ENGINE_TAG`,
`ENGINE_ARCHIVE`, `ENGINE_SHA256`, `ENGINE_BUILT_BY=local:<machine>`).

## In CI

- **Self-hosted runner** (recommended if a spare Mac with 100 GB exists):
  register it on this repo, copy `.github/workflows/chromium-engine.yml`
  to `sydora-engine.yml` with `runs-on: self-hosted`, and drop the
  job-chaining (one job builds in ~3–4 h).
- **Hosted macOS runners**: upstream's `chromium-engine.yml` chains up to 20
  five-hour jobs passing the tree as an artifact (~15–17 h). On a private
  repo macOS minutes count 10×: one engine build is ~10 000 billed minutes,
  far beyond the free allowance. Only worth it if the repo is made public or
  paid minutes are acceptable.

## Verifying an upstream engine before pinning

1. The release notes name the commit and the Actions run that built it:
   check the commit is in `upstream-main` and the run belongs to
   `dpfaffenbauer/OpenArch`.
2. `scripts/fetch-chromium-engine.sh --key` on that commit equals the key in
   the tag.
3. The downloaded zip matches the release's `.sha256`; that value goes into
   `engine.lock`, and `fetch-engine.sh` enforces it from then on.
4. `codesign -dv` of the extracted `Chromium.app` and `Contents/Frameworks/…`
   (OpenArch signs ad hoc; `App/build.sh` re-signs everything with Sydora's
   identity).
