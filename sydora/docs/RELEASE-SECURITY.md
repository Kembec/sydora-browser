# Release security

How a line of Sydora code becomes an update on someone's Mac, which step
is enforced by what, and what is still missing. Status words:
**IMPLEMENTED** (a file enforces it, CI or the script refuses otherwise),
**PARTIAL** (part enforced, the rest named), **NOT AVAILABLE** (needs a
resource this repository does not have; the resource is named).
The controls themselves are defined in
[`sydora/security/STANDARD.md`](../security/STANDARD.md) (this page is the
release side of `SEC-DIST-1`, enforcement and evidence).

## The chain

```
Source → Security Analysis → Dependency Verification → Security/Privacy/Performance
Regression Tests → Build Provenance → Signed & Notarized Release → Verified Update
```

| Step | Status | Enforced by | Missing |
|---|---|---|---|
| **Source** | PARTIAL | Public repository; `sydora/dev/check-public.sh` (no personal data or secrets) in CI (`sydora-ci.yml` › lint) and the pre-push hook; workflows least-privilege and SHA-pinned (`check-actions.sh`) | `main` is **not protected**: no required checks, force pushes and deletion allowed, no required signed commits. Owner action: the ruleset below |
| **Security analysis** | PARTIAL | Secret scan of the full history with gitleaks 8.30.1, pinned by SHA-256 (`sydora-security.yml` › secret-scan; reviewed false positives by fingerprint in `sydora/security/gitleaks-ignore.txt`); Actions hardening (`sydora/scripts/check-actions.sh`); entitlement gate (`sydora/scripts/check-entitlements.sh` + `sydora/security/entitlements-allowlist.txt`) | No static analysis of the Swift code (CodeQL supports Swift on macOS runners and is free for public repositories: a `codeql.yml` workflow plus GitHub code scanning enabled) |
| **Dependency verification** | PARTIAL | `sydora/scripts/check-dependency-pins.sh` (no `@latest`, no unpinned `npx`, no `curl \| sh`, no unpinned `pip`, lockfiles present); the Chromium engine pinned by SHA-256 in `sydora/engine.lock` and checked by `sydora/scripts/fetch-engine.sh`; SPDX SBOM per commit (`sydora/scripts/sbom.sh`, syft 1.57.2 pinned by SHA-256, artifact `sbom-spdx-<sha>`) | The SBOM is not matched against vulnerability data (grype or osv-scanner, pinned the same way); the prebuilt engine is one opaque binary in it (its CVEs are tracked by `check-chromium-security.sh` / `sydora-security-watch.yml` and the Chromium update protocol, not by the SBOM) |
| **Regression tests** — security | IMPLEMENTED | `sydora/tests/distribution-guard.test.sh` (publish/install/manifest/update-trust guards) and `sydora/tests/release-gate.test.sh` (the gate scripts, `update.sh verify/install` refusals end to end), on Linux and macOS (`sydora-security.yml` › release-gate-tests, `sydora-ci.yml` › lint/build) | — |
| — privacy | PARTIAL | Import self-test in CI (`sydora-ci.yml` › build): per-profile isolation, re-encrypted cookies, isolated data folder | No test that the app makes no unexpected network requests (needs a recorded-traffic self-test) |
| — performance | NOT AVAILABLE | Measured by hand (`sydora/docs/PERFORMANCE.md`) | A quiet, dedicated macOS runner (shared runners are too noisy for a regression threshold) |
| **Build provenance** | PARTIAL | `release.sh` builds from a clean worktree of the new tag; the signed manifest records version, build, commit, upstream commit, engine tag and engine SHA-256 | No SLSA provenance attestation: releases are built on the maintainer's Mac, not by CI. Needs a release workflow on a GitHub-hosted macOS runner behind a protected `release` environment (required reviewer) holding the signing material, plus `actions/attest-build-provenance`. Builds are not shown to be reproducible |
| **Signed & notarized release** | PARTIAL | `manifest.json` signed with the Ed25519 release key (`ssh-keygen -Y sign`, namespace `sydora-release`) by `release.sh`; the manifest carries `channel`, `issuedAt`, `expiresAt` | The community build is **ad-hoc signed and not notarized** (`TEAM_ID` empty). Needs an Apple Developer ID Application certificate (`SIGN_IDENTITY`, `TEAM_ID`) and notarization credentials (an App Store Connect API key or a `notarytool` keychain profile), then `xcrun notarytool submit --wait` and `xcrun stapler staple` in `release.sh` before zipping. `App/build.sh` already signs with the hardened runtime and a timestamp when `SIGN_IDENTITY` is set |
| **Verified update** | IMPLEMENTED | `sydora/scripts/update.sh` + `sydora/scripts/lib/distribution.sh` (below), tests in both test files | Key rotation by signed statement is specified, not implemented (below) |

## Update trust: what `update.sh` guarantees

Every guarantee is a function in `lib/distribution.sh` with a positive and a
negative test.

| Guarantee | Before RF-006 | Now |
|---|---|---|
| Manifest signature checked with the pinned key before any field is read | Held: `fetch_manifest` and `verify` ran `ssh-keygen -Y verify` first | Same order, now one function `sydora_trusted_manifest`; tests: field changed after signing, foreign key, other namespace, missing signature |
| Key revocation | — | `~/.config/sydora/revoked_keys` (OpenSSH KRL, `ssh-keygen -k`) passed as `-r`; absent file = nothing revoked. `valid-before` in `allowed_signers` expires a key |
| No downgrade / rollback attack | Partial: refused unless `install --allow-downgrade` | No override at all on the network path; going back is only `update.sh rollback` (local copy, no network). Build numbers must be decimal: a build field such as `a[$(cmd)]` (in a manifest signed by a stolen key, or an installed app's Info.plist) used to be arithmetic-evaluated, and so run, by `[[ -gt ]]` |
| No freeze / replay of an old release | — | `issuedAt`/`expiresAt` (signed); refused once expired, older than **90 days** whatever `expiresAt` says, or issued >1 day in the future. 90 days ≈ three Chromium majors and a dozen weekly security fixes: a "newest" release older than that is either a frozen/replayed list or too stale to trust; `update.sh check` reports it instead of saying all is well. Manifests without the fields are refused (released before this check) |
| Artifact bound to the manifest | Held: SHA-256 and size compared | Same, in `sydora_artifact_guard`; plus the archive name must be a plain `.zip` file name (no path) |
| Tag bound to the manifest | — | `sydora-v<version>` must be the signed version (no mix-and-match of a tag and another release's manifest) |
| Development vs production builds | — (a dev build has `SydoraChannel=nightly`, build 0, but nothing checked it) | Release manifests must say `channel: stable` and `build ≥ 1`; the app in the zip must be a `stable` build; an install (network or `install-local`) never replaces a build of another channel unless `SYDORA_REPLACE_CHANNEL=1` |
| Code signature of the app | Held: `codesign --verify --deep --strict`, bundle id, team if set, build = manifest | Unchanged |
| Distribution separation | Held: manifest names distribution, bundle id, repository; installed bundle id must match | Unchanged |

## TUF evaluation

The scheme is one offline Ed25519 key signing one manifest per release; the
trust root is a local `allowed_signers` file, never fetched.

| TUF property | Covered? | How / why not |
|---|---|---|
| Arbitrary installation | Yes | Signature + SHA-256 + size + code signature |
| Rollback | Yes | Build must exceed the installed build (TUF compares metadata versions; we compare the installed app, which is stricter for a single-artifact product) |
| Indefinite freeze | Bounded | 90-day maximum age and `expiresAt`. TUF's **timestamp role** (short-lived, frequently re-signed by an online key) would bound it to hours; we have no online key |
| Mix-and-match | Mostly | One metadata file per release, bound to its tag. No **snapshot role**: there is no signed list of all current metadata, so an attacker controlling the release list can still hide the newest release (up to the freeze bound) |
| Endless data | Partial | Size is checked after download; `gh release download` does not cap it while downloading |
| **Root role / root rotation** | Manual | `allowed_signers` is the root: several keys per principal and `valid-after`/`valid-before` work today (tested), but a client learns a new key only by editing the file |
| **Targets role** | Yes, flat | The manifest is the targets metadata of a single target; **no delegations** (not needed: one product, one signer) |
| **Threshold signing** | No | One key. `ssh-keygen -Y` has no k-of-n; it would need a second principal and two signatures checked in `sydora_trusted_manifest` |
| Key compromise | Weak | A stolen release key signs anything until each client revokes it; recovery needs an out-of-band channel (below) |

Moving to TUF proper (e.g. go-tuf/python-tuf with an online timestamp key)
is worth it only with an in-app updater or a release CI; with a manual
`update.sh`, the freshness bound plus revocation covers the main attacks.

### Release key rotation and revocation

What works today (tested in `distribution-guard.test.sh`):

1. **Planned rotation.** Make the next key on the release Mac
   (`ssh-keygen -t ed25519 -C sydora-release-2 -f ~/.config/sydora/release_ed25519.next`).
   Publish its fingerprint in the release notes of a release signed by the
   **current** key and in `sydora/README.md` (protected `main`, signed
   commit). Users add a second line for the principal:
   `sydora-release valid-after="YYYYMMDD" <next public key>` to
   `~/.config/sydora/allowed_signers`. After the switch date, releases are
   signed by the new key; the old line gets `valid-before="YYYYMMDD"`, then
   is removed.
2. **Revocation (compromise).** Publish the old public key in a KRL:
   `ssh-keygen -k -f revoked_keys old.pub`. Users install it as
   `~/.config/sydora/revoked_keys` (or `ssh-keygen -k -u -f` to add to an
   existing one); `update.sh` then refuses anything that key signed, at once.
   The announcement must come through a channel the stolen key cannot fake:
   a signed commit on protected `main` and the repository's security
   advisory.

Specified, not implemented (it changes the user's trust store without them
editing it, which is the owner's decision):

3. **Signed key-rotation statement.** `sydora/keys/rotation-<n>.txt` holds
   the new `allowed_signers` line (principal, `valid-after`, key) and is
   signed by the current key in a separate namespace,
   `sydora-key-rotation`, so no release signature can be replayed as a
   rotation and vice versa. `update.sh trust-rotate <file>` would verify it
   with the current `allowed_signers` (and the KRL), show the fingerprint,
   ask, and append the line. Each statement names its predecessor's
   fingerprint, so a chain can be followed from any old root.
4. **Pre-committed next key** (embedding the next key). The signed manifest
   gains `nextSigner` (the next key's `allowed_signers` line with
   `valid-after`); after a manifest verifies, `update.sh` offers to add it.
   A thief of the current key could pre-commit their own key, so this only
   helps when combined with 3 and announced out of band; it removes the
   manual step for planned rotations.

## Branch protection and repository settings (owner, not run here)

`main` is unprotected today. Recommended ruleset; the commands are for the
owner to run:

- Target: the default branch. Enforcement: active. No bypass actors.
- **Block force pushes** (`non_fast_forward`) and **deletion**.
- **Require a pull request** (0 approvals for a single maintainer; dismiss
  stale approvals; require conversation resolution).
- **Required status checks, strict (branch up to date)**, by job name:
  `lint`, `build` (Sydora CI); `secret-scan`, `actions-hardening`,
  `dependency-pins`, `entitlements`, `release-gate-tests (ubuntu-latest)`,
  `release-gate-tests (macos-latest)`, `sbom` (Sydora security).
- **Linear history: no.** Upstream syncs and branch integrations land as
  merge commits (`git log --merges`); requiring linear history would force
  rewriting them.
- **Signed commits: yes once the maintainer signs** (SSH signing:
  `git config gpg.format ssh`, `user.signingkey`, `commit.gpgsign true`,
  key added on GitHub as a signing key). Enabling it before that blocks
  every merge.
- Tags `sydora-v*`: block update and deletion, so a published release tag
  can never be moved.

```sh
R="$(. sydora/identity.env; echo "$REPOSITORY")"
cat > /tmp/main-ruleset.json <<'JSON'
{
  "name": "main",
  "target": "branch",
  "enforcement": "active",
  "conditions": { "ref_name": { "include": ["~DEFAULT_BRANCH"], "exclude": [] } },
  "rules": [
    { "type": "deletion" },
    { "type": "non_fast_forward" },
    { "type": "pull_request", "parameters": {
        "required_approving_review_count": 0, "dismiss_stale_reviews_on_push": true,
        "require_code_owner_review": false, "require_last_push_approval": false,
        "required_review_thread_resolution": true } },
    { "type": "required_status_checks", "parameters": {
        "strict_required_status_checks_policy": true,
        "required_status_checks": [
          { "context": "lint" }, { "context": "build" },
          { "context": "secret-scan" }, { "context": "actions-hardening" },
          { "context": "dependency-pins" }, { "context": "entitlements" },
          { "context": "release-gate-tests (ubuntu-latest)" },
          { "context": "release-gate-tests (macos-latest)" },
          { "context": "sbom" } ] } }
  ]
}
JSON
gh api -X POST "repos/$R/rulesets" --input /tmp/main-ruleset.json
# Later, once commits are signed:  add { "type": "required_signatures" } to "rules".

cat > /tmp/tag-ruleset.json <<'JSON'
{ "name": "release tags", "target": "tag", "enforcement": "active",
  "conditions": { "ref_name": { "include": ["refs/tags/sydora-v*"], "exclude": [] } },
  "rules": [ { "type": "deletion" }, { "type": "update" }, { "type": "non_fast_forward" } ] }
JSON
gh api -X POST "repos/$R/rulesets" --input /tmp/tag-ruleset.json

# Actions: read-only default token, no PR approvals by Actions, SHA pinning required.
gh api -X PUT "repos/$R/actions/permissions/workflow" -f default_workflow_permissions=read -F can_approve_pull_request_reviews=false
gh api -X PUT "repos/$R/actions/permissions" -F enabled=true -f allowed_actions=all -F sha_pinning_required=true
# Secret scanning with push protection (free for public repositories).
gh api -X PATCH "repos/$R" -f 'security_and_analysis[secret_scanning][status]=enabled' \
  -f 'security_and_analysis[secret_scanning_push_protection][status]=enabled'
```

`sha_pinning_required` (GitHub's "require actions to be pinned to a full-length
commit SHA" policy; check the field in the current REST docs before use) makes GitHub itself refuse unpinned actions, the
same rule `check-actions.sh` applies (it includes GitHub's own `actions/*`:
their tags move, e.g. `v4` follows every `v4.x`). Turn it on only after every
workflow in the repository is pinned — the inherited disabled workflows too, or
GitHub refuses them when re-enabled.

## Running the gate locally

    sydora/scripts/check-actions.sh
    sydora/scripts/check-dependency-pins.sh          # --all: include upstream-only paths
    sydora/scripts/check-entitlements.sh             # or: … App/build/Sydora.app
    sydora/scripts/sbom.sh --out /tmp/sbom.spdx.json
    sydora/tests/release-gate.test.sh
    sydora/tests/distribution-guard.test.sh

Pins to bump together, after checking the release's checksums file and
GitHub's asset digest agree: gitleaks (`sydora-security.yml`, env), syft
(`sbom.sh`, `SYFT_VERSION` and four SHA-256s), actions (commit SHA with the
version as a comment).
