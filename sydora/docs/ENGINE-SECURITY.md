# Engine security lifecycle

How Sydora knows whether its Chromium engine is behind Chrome on security,
and what an engine build of its own depends on. Moving the pin is the
Chromium update protocol in [ENGINE.md](ENGINE.md); this file is the
measurement that protocol can call.

    sydora/scripts/check-chromium-security.sh            # summary; exit 0/1/2
    sydora/scripts/check-chromium-security.sh --json     # the full report
    python3 sydora/tools/chromium_security.py status --pinned 158.0.8127.91

## Targets

Operational **targets**, not claims. They count as met only once there is
operational evidence (watch runs and pin moves inside them); until then
they are what the watch measures against.

| The pin lacks… | Target: engine built, pinned and released within | Class |
|---|---|---|
| a fix for a vulnerability Google says is exploited "in the wild" | 24 hours | `exploited` |
| a Critical fix | 48 hours | `critical` |
| any other security fix (High, Medium, Low, or severity not given) | 72 hours | `security` |
| a newer stable milestone | 7 days | `milestone` |

Each clock starts when the fix was published: the `<published>` time of the
first Chrome Releases post that ships it. The milestone clock starts at the
post that promotes the milestone to stable; without one yet, when
VersionHistory serves the milestone to at least half of a rollout group (an
early-stable rollout to a few percent does not start it). A milestone's
post usually lists security fixes too, and those count with their own,
shorter targets.

The protocol in ENGINE.md (another branch at the time of writing) states
"Critical/High within 72 h"; the targets here are stricter for exploited
(24 h) and Critical (48 h) fixes. The two must be reconciled by the owner.

## How skew is computed

Sources, official only, read over HTTPS with a 20 s timeout, a generic
User-Agent (`sydora-security-check`) and no redirects followed:

- Google's VersionHistory API,
  `versionhistory.googleapis.com/v1/chrome/platforms/mac/channels/stable/versions`
  and `…/versions/all/releases` (filtered to the pin's milestone minus one
  and newer): every stable version for Mac and when each was served to
  what fraction. **Latest stable** = the highest version being served now
  to a fraction above 0.
- The Chrome Releases blog's Atom feed,
  `chromereleases.googleblog.com/feeds/posts/default/-/Stable%20updates?redirect=false`
  (the blog's own feed, label "Stable updates"; without `redirect=false`
  it redirects to a third-party feed host over plain HTTP). Only posts
  titled exactly "Stable Channel Update for Desktop" count. From each: the
  versions it ships (`158.0.8127.107/.108` → both; the lowest is the
  fixed-in version), every `CVE-YYYY-N` with its severity
  (`Critical|High|Medium|Low CVE-…`, else `Unknown`), and the CVEs named in
  "an exploit for CVE-… exists in the wild". Pages of 50 posts are read
  (up to 4) until one ships a version at or before the pin.

Then, with versions compared numerically per component
(`158.0.8127.91 < 158.0.8127.100`):

- **Missing fixes**: the CVEs of every post whose lowest version is above
  the pin, minus those a post of the pin's own milestone at or below the
  pin already lists. Per CVE: highest severity, in-the-wild flag, lowest
  fixed-in version, earliest publication, class, deadline, overdue.
- **Behind**: milestones (latest stable's major − the pin's), patches (newer
  stable versions on the pin's milestone), versions (all newer stable).
- **Skew class**: the most urgent class among missing fixes and the
  milestone; **status** `breached` if any deadline has passed, `pending`
  if there is skew inside its targets, `current` if none.
- Also reported, without a deadline: posts whose security notes are "to be
  updated shortly", and newer stable versions no desktop post names
  (respins; their fixes, if any, count once a post lists them).

## Exit codes

| Code | Meaning |
|---|---|
| 0 | within the targets (`current` or `pending`; the report lists each pending deadline) |
| 1 | a target is breached |
| 2 | cannot determine: a source unreachable, an HTTP error, malformed JSON/XML, an empty feed, a schema change (missing keys, a desktop post naming no version, a post declaring security fixes but listing none this tool reads, "in the wild" without a readable CVE), the feed not reaching back to the pin, a bad pin or argument, or an internal error |

It fails closed: when a source fails it reports `unknown`, never 0. The
wrapper turns any other exit code, a missing report or a malformed
`CHROMIUM_VERSION` in `engine.lock` (read, never sourced) into 2.

## The watch

`.github/workflows/sydora-security-watch.yml`, every 6 hours and by hand,
`permissions: contents: read, issues: write`, the one third-party action
(`actions/checkout`) pinned by commit SHA, issues through `gh` with the
run's `GITHUB_TOKEN`:

1. runs `sydora/tests/chromium-security.test.sh` (fixtures, no network): if
   the watch's own parser is broken, that is exit 2;
2. runs the check, keeps the JSON report;
3. exit 1 → one issue **"Engine security skew"** (found by exact title,
   created or its description replaced; a comment only when the facts
   change); exit 2, a crash or a cancelled check → one issue **"Engine
   security watch cannot determine status"**, and the run fails; exit 0
   closes the skew issue; 0 or 1 closes the "cannot determine" issue.

Issue text holds public facts only: versions, CVE ids, severities, the
in-the-wild flag, dates, deadlines and links to the official posts. Never
bug titles, bug tracker links or exploit details.

## Failure modes and limits

- Blog lag: CVEs appear in a post a day or so after a version ships, and a
  promotion post may say "Security changes will be updated shortly". The
  clock still starts at the post's publication, so lag only shortens the
  time left, never extends it.
- Respins without a post (e.g. `158.0.8127.109`) are listed but carry no
  deadline: the blog is the only official source of what they fix.
- A fix backported only to an Extended Stable post is not counted for a pin
  on the current milestone (title filter); the stable post lists it.
- A layout change of the blog or the API is exit 2 by design: the watch
  then opens its own issue instead of going quiet.
- Rate limits or outages of either source are exit 2 until they recover;
  the "cannot determine" issue closes itself on the next good run.
- The check measures the **pin** (`engine.lock`), not what users run.
  Released builds embed the engine they were built with; after a pin moves,
  users are covered only once a release ships it.

## An engine of our own: the dependency chain

Status on 8 Dec 2026, from this repository's files and its GitHub state.
"Verified" means read in the code or seen on GitHub, not that a build ran.

1. **Chrome source at a stable tag.** `scripts/build-chromium.sh sync`
   clones depot_tools, writes `.gclient` for
   `chromium/src.git@refs/tags/<engine/chromium/VERSION>` (`target_os mac`,
   PGO profiles only for `OFFICIAL=1`), `gclient sync --no-history`, then
   `gclient runhooks`. Network: chromium.googlesource.com (throttles above
   ~4 parallel fetches, `JOBS`).
2. **The layer.** `engine/chromium/apply.sh <src>` (idempotent): copies
   `engine/chromium/openarch` to `src/openarch` (`//openarch:core`) and the
   bridge headers from `App/Sources/OpenArchCore/include`; copies three hook
   headers into `chrome/browser` and `ui/views/controls/webview`; edits 25
   Chrome files (sources, `BUILD.gn`, export/order lists) by exact-text replacement (start-up parts, app delegate
   and menus, new-tab/key/navigation/dialog/file-chooser/permission/
   context-menu/DevTools hooks, WebView, extension install UI, keychain
   key providers, Views dialogs, browser window factory); exports
   `_OpenArchEngineMain` and the bridge's Objective-C classes from the
   framework; links `//openarch:core` into `chrome_dll`. Each edit fails
   with a message when Chrome's text moved: that is the per-milestone
   maintenance work.
3. **Configure and build.** `gen` writes `out/OpenArch/args.gn` (arm64,
   release, non-component, no symbols, H.264/AAC, `OFFICIAL=1` →
   `is_official_build`); `build` runs `autoninja -C out/OpenArch chrome`.
   Needs Xcode (`DEVELOPER_DIR`, default `/Applications/Xcode.app`), its
   Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`) and
   Python 3. Upstream's own figures (not measured here): ~35 GB checkout +
   25–35 GB `out/` (plan for 80 GB free; CI warns the tree reaches 60–70 GB),
   ~1 h sync + ~2.5 h non-official build on a Max-class Apple silicon chip;
   an official build takes several hours more.
4. **Package and pin.** `scripts/chromium-engine-ci.sh distrib`:
   `ditto -c -k --keepParent Chromium.app <archive>.zip` and a `.sha256`;
   `publish` uploads both to the pre-release `engine-<version>-<key>`
   (`key` = hash of the layer, hooks, bridge headers and build scripts,
   `scripts/fetch-chromium-engine.sh --key`). `sydora/engine.lock` pins
   the SHA-256 and `sydora/scripts/fetch-engine.sh` refuses other bytes.
5. **Signing.** The engine is ad-hoc signed by the build; `App/build.sh`
   re-signs every nested bundle with `SIGN_IDENTITY` (hardened runtime,
   timestamp) or ad hoc when empty.

CI for it, from the workflow files (OpenArch's, kept unchanged):

| Workflow | Runners | Secrets / tokens | State in this repository |
|---|---|---|---|
| `chromium-engine.yml` | `ubuntu-latest` (check, publish) + a chain of up to 20 × 360-min jobs on `macos-26` (input `runner`), tree passed as 1 GB-part artifacts, ~15–17 h | `github.token` only (`contents: write` for the release, `actions: write` for artifacts); actions pinned by tag, not SHA | **active**, never run |
| `update-chromium-engine.yml` | `macos-latest` | `vars.UPDATE_APP_CLIENT_ID`, `secrets.UPDATE_APP_PRIVATE_KEY` (a GitHub App that opens and auto-merges PRs) | disabled |
| `security-release.yml` (tags a release when a High/Critical CVE ships) | `ubuntu-latest` | `github.token` with `contents: write` | disabled |

What is missing today for an independent, trustworthy engine:

- **Compute**: no self-hosted runner is registered; `chromium-engine.yml` has
  never run here, so neither its duration nor its success on this
  repository's runners is verified. A local build needs ~80 GB free.
- **Provenance**: nothing attests how an engine was built. Needed: on CI,
  `actions/attest-build-provenance` (Sigstore, SLSA provenance) over the
  zip, checked before pinning (`gh attestation verify`); for a local build,
  a signed statement (Chromium tag commit, layer key, `args.gn`, Xcode
  version, builder) with the release key (`ssh-keygen -Y sign`, a namespace
  of its own), and `ENGINE_BUILT_BY=local:<machine>`. Pin both the zip's
  SHA-256 and the attestation.
- **Signing identity**: none in this public repository by design;
  `SIGN_IDENTITY` is the builder's. Without a Developer ID the app (and the
  engine inside it) is ad hoc: no notarization, and Chromium's mock
  keychain.
- **Reproducibility**: Chromium official builds are not bit-for-bit
  reproducible here; trust rests on the attested builder, not on
  rebuilding.
- **Time to target**: with a hosted-runner chain of ~15–17 h plus layer
  fixes, the 24 h and 48 h targets are reachable only for patch updates
  whose layer applies unchanged, and only once the chain has been proven.
