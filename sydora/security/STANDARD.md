# Sydora Security & Privacy Standard

**This file is the canonical standard.** `AGENTS.md`, `CLAUDE.md`, CI and
the docs point here instead of restating it. Its machine-checked half is
[`controls.json`](controls.json) (one entry per control: guarantee, status,
gap, verifiers); [`chromium-exceptions.json`](chromium-exceptions.json)
and [`extension-permissions.json`](extension-permissions.json) register
every exception; [`THREAT-MODEL.md`](THREAT-MODEL.md) says what each
control is for. `sydora/scripts/check-security-standard.sh` fails CI when
they disagree with each other or with the code.

Four invariants, in this order when they conflict:

1. **Security by design** — a new capability ships with its control and a
   test that fails when the control breaks.
2. **Privacy by default** — nothing leaves the Mac unless the user asked
   for it, at that moment.
3. **Agent-native security** — agents get capabilities the browser grants
   and checks itself, never trust in the model or its client.
4. **Performance by architecture** — a protection's cost is measured and
   optimised, never used as a reason to weaken it
   (`sydora/docs/PERFORMANCE.md`).

## Rules for every change

- A change that touches a domain below keeps its controls passing, and
  adds or updates a control when it adds an entry point (a port, a
  permission, a switch, a data flow, an executable dependency).
- Status words mean what `controls.json` says. Nothing is called
  *enforced* without a blocking verifier; *inherited* Chromium protections
  are not claimed until tested on Sydora's binary.
- Exceptions are registered, with the compensating control, or they fail
  the check. Removing a protection to make a test pass is not allowed.
- Findings that would help an attacker go to the private channel in
  [`SECURITY.md`](../../SECURITY.md), never into public issues, commits or PRs.

## Controls

| Domain | Control | Guarantee (short) | Status |
|---|---|---|---|
| Processes | SEC-PROC-1 | No switch weakens sandbox or site isolation | partial (static) |
| Processes | SEC-CHR-1 | Every Chromium switch / disabled feature registered with its compensating control | enforced |
| Profiles | SEC-PROF-1 | Separate user-data folder per profile; no cross-profile sessions | enforced |
| Network | SEC-NET-1 | No TLS interception or certificate bypass; HTTPS-First stays on | partial |
| Navigation | SEC-NAV-1 | Phishing and malware protection | inherited, unverified |
| Credentials | SEC-CRED-1 | Everyday data: login keychain always, never the mock key | enforced |
| Credentials | SEC-CRED-2 | Everyday key only on the everyday folder; foreign copies refused | enforced |
| Credentials | SEC-CRED-3 | Production launch: no command-line switches, DevTools only by sealed grant | enforced |
| Extensions | SEC-EXT-1 | Built-in extension privileges registered and justified | partial |
| AI | SEC-AI-1 | Server-side authorization, deny by default, grant per chat | enforced |
| AI | SEC-AI-2 | No non-web addresses; no typing into or reading secrets | enforced |
| AI | SEC-AI-3 | Page content marked as untrusted data | partial |
| AI | SEC-AI-4 | Local endpoints refuse Origin and foreign Host; no secrets on argv | enforced |
| AI | SEC-AI-5 | AI control sealed and expiring; pinned DevTools MCP | enforced |
| AI | SEC-AI-6 | Local audit log without secrets | enforced |
| Privacy | SEC-PRIV-1 | Page chats send only what the user chose | partial |
| Privacy | SEC-PRIVENG-1 | Filter lists verified before use, last good set kept | partial |
| Telemetry | SEC-TEL-1 | No behavioural tracking; crash reports by hand only | enforced |
| Recordings | SEC-REC-1 | Consent per recording, stated retention | n/a |
| Sync | SEC-SYNC-1 | End-to-end encryption | n/a |
| Distribution | SEC-DIST-1 | Signed releases, verified updates, no downgrade or freeze | partial |
| Dependencies | SEC-DEP-1 | Pinned executables, SBOM, secret scanning | enforced |
| Dependencies | SEC-ENG-1 | Engine security skew measured, fail-closed, with targets | partial |
| Cryptography | SEC-CRYPTO-1 | No home-made crypto; PQ via Chromium | inherited, unverified |

Gaps and verifiers for each row: `controls.json`.

## Domain notes

**Credentials and launch (SEC-CRED-1…3).** Chromium's
`KeychainKeyProviderUserDataDirProtection` must stay off (Sydora always
runs on a folder of its own). What it protected is kept by
`SydoraSecurity.LaunchPolicy`: the launch kind (production: the everyday
folder; development: `OPENARCH_DATA_DIR`; self-test) decides the keychain
item, whether the mock key is allowed, which arguments reach Chromium, and
whether a DevTools port may open. Tests: `swift test --package-path
sydora/security`, `selftest --keychain-test`, `sydora/dev/launch-guard-e2e.sh`.

**AI (SEC-AI-1…6).** Capabilities: *read* (list, read, scroll) always;
*capture* (screenshot: a picture shows what read_page redacts), *navigate*
and *interact* (open, navigate, back, click, type) after the chat's grant;
*sensitive* never. The grant lives as long as the chat. Page-written text
(page text, tab titles and addresses) reaches the model inside an
`<untrusted-web-content>` block; refusals never echo the address.
`SydoraSecurity.AgentPolicy` decides; `BrowserTools` enforces before any
tool runs; `agent-audit.jsonl` records. The DevTools port (AI control) is
the developer capability for outside tools; while it is on it reaches every
profile — the reason it is sealed, expiring and off by default. A grant
opens only with the keychain's secret (never the mock keychain's public
password); the port stays open until the browser quits, so expiry acts at
the next launch.

**Dependencies (SEC-DEP-1, SEC-AI-5).** Executable dependencies are exact
versions picked at least 14 days after release, moved with a review of the
release notes; GitHub Actions by commit SHA. Downloaded tools run only
after their SHA-256 matches the one written next to the version.

| Executable | Pinned at | Where | Checked by |
|---|---|---|---|
| chrome-devtools-mcp (npx, AI control) | 1.14.0 | `App/Sources/OpenArch/Model/AIControl.swift` | `no-latest` rule, `check-dependency-pins.sh` |
| gitleaks (CI secret scan) | 8.30.1 + SHA-256 | `.github/workflows/sydora-security.yml` | `check-dependency-pins.sh` |
| syft (SBOM) | 1.57.2 + SHA-256 | `sydora/scripts/sbom.sh` | `release-gate.test.sh` |
| GitHub Actions | commit SHA | `.github/workflows/sydora-*.yml` | `check-actions.sh` |

A new executable dependency is added to this table in the same change.

**Engine (SEC-ENG-1).** Targets: actively exploited 24 h, Critical 48 h,
other security fixes 72 h, new stable milestone 7 days, measured from the
publication of the fix. The Chromium update protocol (`sydora/docs/ENGINE.md`)
is how they are met; `sydora/docs/ENGINE-SECURITY.md` is how they are
measured. These are targets, not claims, until there is operational evidence.

**Cryptography (SEC-CRYPTO-1).** Sydora's own code uses CryptoKit (HKDF,
HMAC-SHA256) and the platform keychain; TLS and post-quantum key exchange
come from Chromium and follow its defaults. No experimental cryptography.

## Review and release blocking

- Every PR: CI runs the checks named by the verifiers; a failing one blocks
  the merge (branch protection: `sydora/docs/RELEASE-SECURITY.md`).
- A release is blocked while `SEC-ENG-1` reports a breach of the
  actively-exploited or Critical target, or any *enforced* control fails.
- Indicators, from the checks themselves: engine skew (fixes missing,
  oldest overdue), number of controls by status, open private reports and
  their age. Nothing here simulates monitoring that does not run.
