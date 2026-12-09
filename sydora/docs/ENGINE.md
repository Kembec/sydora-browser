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
      SYDORA_ENGINE_APP="$CHROMIUM_DIR/src/out/Sydora/Chromium.app" App/build.sh

  `OFFICIAL=1` gives the same official build as CI (several hours longer).

### 5. Fix the layer (when `apply` or the build fails)

This is the real maintenance work of a major version. Fix the hooks in
`engine/chromium/apply.sh` / `engine/chromium/hooks` and the layer in
`engine/chromium/sydora` on the same branch, until it applies and builds.
A change there changes the key (`scripts/fetch-chromium-engine.sh --key`),
so the engine is built again for it. Write what Chrome changed under
"Learned" in `docs/chromium-engine.md`.

### 6. Publish

CI publishes by itself. A local build is published by hand:

    cd "$CHROMIUM_DIR/src/out/Sydora"
    ditto -c -k --sequesterRsrc --keepParent Chromium.app sydora-engine-<version>-macos-arm64.zip
    shasum -a 256 sydora-engine-<version>-macos-arm64.zip > sydora-engine-<version>-macos-arm64.zip.sha256
    TAG="engine-<version>-$(scripts/fetch-chromium-engine.sh --key)"
    gh release create "$TAG" --repo Kembec/sydora-browser --prerelease \
      --title "Engine <version> (built locally from <commit>)" sydora-engine-<version>-macos-arm64.zip*

and its symbols with it (see "Symbols and crash reports" below):

    CHROMIUM_VERSION=<version> scripts/chromium-engine-symbols.sh pack "$CHROMIUM_DIR/src/out/Sydora" /tmp/engine-symbols
    gh release upload "$TAG" --repo Kembec/sydora-browser /tmp/engine-symbols/sydora-engine-<version>-macos-arm64-dSYMs.zip*

### 7. Pin

Update `sydora/engine.lock` from the release:

| Key | Value |
|---|---|
| `CHROMIUM_VERSION` | the Chrome version |
| `ENGINE_TAG` | `engine-<version>-<key>` |
| `ENGINE_ARCHIVE` | the zip's name |
| `ENGINE_SHA256` | from the release's `.sha256`, checked against the downloaded zip |
| `ENGINE_BUILT_BY` | `sydora-ci` (with the run's URL in the commit message), `local:<machine>`, or `inherited-ci` for the 158 transition copies |

`sydora/scripts/fetch-engine.sh` downloads only from `ENGINE_REPO` and
refuses any byte that does not match `ENGINE_SHA256`.

### 8. Verify

- `App/build.sh` and `sydora/dev/selftest.sh --import-test`: `DONE failures=0`.
- `codesign -dv` of the extracted `Chromium.app`; `App/build.sh` re-signs it
  with the build's identity.
- The release has `sydora-engine-<version>-macos-arm64-dSYMs.zip`, and
  `scripts/chromium-engine-symbols.sh fetch <tag>` lists the framework's
  UUID as `dwarfdump --uuid` gives it for the pinned engine's framework.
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

## Symbols and crash reports

The shipped engine is stripped: a crash in it reads
`Chromium Framework  ChromeMain + 63452712`, which says nothing. Every
engine release built since the symbols were added also carries
`sydora-engine-<version>-macos-arm64-dSYMs.zip` (with its `.sha256`): one
`.dSYM` per Mach-O file of `Chromium.app` (the framework, the app, the
helpers, ANGLE's and SwiftShader's libraries, the crashpad handler) and
`UUIDS.txt`, the UUID of each.

**Where they come from.** An official build strips what it links and, as
long as `enable_dsyms` is false (`scripts/build-chromium.sh`), keeps an
unstripped copy of each binary as `out/Sydora/<name>.unstripped`
(Chromium's `build/config/apple/symbols.gni`, `save_unstripped_output`).
Stripping does not change a binary's UUID. After the engine is zipped,
`scripts/chromium-engine-symbols.sh pack` checks that each copy has the
shipped file's UUID, makes its dSYM with `dsymutil`, checks the dSYM's UUID
again and zips them; the publish job adds the zip to the release. The engine
is not changed and the script is not part of the engine's key, so the
symbols cost no extra build. A failure there only warns: a day-long build is
never lost over symbols, and the release then says in the run's annotations
that it has none.

**What they give.** Function names (the symbol table), not file and line:
the engine is built with `symbol_level = 0`. Line numbers would need
`symbol_level = 1` and `enable_dsyms = true`, which change every compile
command (a new key, a larger tree to pass between jobs, a longer final link
plus `dsymutil` over the DWARF inside the six-hour job); not measured, see
"Open" in `docs/chromium-engine.md`.

**Cost.** No compile or link time. `dsymutil` over a symbol table with no
DWARF takes seconds per binary in the job that finishes, well inside the
hour each job keeps after `BUILD_UNTIL_MINUTE` (300 of 360 minutes). The
zip is expected in the tens of MB next to the ~160 MB engine (the symbol
table of a ~250 MB framework); the job prints its real size, record it
here after the first engine that has it.

**Older engines have none.** The 158 transition copies and every engine
built before this change were published without symbols, and their build
trees are gone: their crashes cannot be symbolicated. A crash seen on one
of them can only be traced by reproducing it on an engine that has dSYMs.

### Symbolicating a crash report

1. **Which engine.** The report's `usedImages` entry for `Chromium
   Framework` has its UUID (Console shows it under "Binary Images"). The
   app's commit is `SydoraCommit` in its `Info.plist`
   (`plutil -p <app>/Contents/Info.plist | grep Commit`); its engine is
   `ENGINE_TAG` in that commit's `sydora/engine.lock`
   (`git show <commit>:sydora/engine.lock`). `dwarfdump --uuid` of the
   app's `Contents/Frameworks/Chromium Framework.framework/Chromium
   Framework` must give the report's UUID.
2. **Fetch its dSYMs**, checked against their SHA-256, into
   `Vendor/engine-symbols/<tag>` (git-ignored):

       scripts/chromium-engine-symbols.sh fetch engine-<version>-<key>

3. **Symbolicate** the crashed thread (and the last exception backtrace of
   an abort; `--all-threads` for every thread). Each image is matched to a
   dSYM by UUID; a frame whose image has none keeps the report's symbol.
   Exit 1 means no dSYM matches: wrong release, or an engine without
   symbols.

       python3 -I scripts/symbolicate-ips.py <report>.ips Vendor/engine-symbols/<tag>

4. **By hand, one address:** the image's load address is `base` in
   `usedImages` (or the start of its range under "Binary Images"); a
   frame's address is that plus its `imageOffset` (the `+ <n>` after
   `ChromeMain` is not an offset into anything useful).

       atos -arch arm64 -l <base> \
         -o "Vendor/engine-symbols/<tag>/Chromium Framework.dSYM/Contents/Resources/DWARF/Chromium Framework" \
         <base + imageOffset> ...

   For example `base` 0x110000000 and `imageOffset` 0x3e2004c give the
   address 0x113e2004c.
5. **Xcode and lldb** find a dSYM by UUID through Spotlight: after
   `mdimport Vendor/engine-symbols/<tag>`, lldb's `crashlog <report>.ips`
   (`command script import lldb.macosx.crashlog` first) symbolicates the
   whole report. `symbolicatecrash` reads only the old text format, not
   `.ips` JSON.

## History

The 158 engines pinned before this protocol (`engine-158.0.8127.88-…`,
`engine-158.0.8127.91-…`) were built by the CI of the project Sydora
started from and are kept as copies in this repository's releases, with
the same SHA-256 (`ENGINE_BUILT_BY=inherited-ci`). The first engine Sydora
builds itself replaces them.
