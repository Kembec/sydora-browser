# Privacy constitution

> **Nothing leaves the Mac unless the user asked for it, or it keeps the user safe.**

Sydora is a browser for people who live in Google Workspace and other web
tools all day, in several organisations at once. It must work with those
tools without handing them, or anyone else, more than the user chose to
send. This file is the **canonical** statement of Sydora's privacy rules;
`AGENTS.md` points here and nothing else repeats them. The machine-checked
half is [`sydora/security/egress.json`](../security/egress.json) (the egress
registry); the checks are listed with every invariant below.

Sydora does not promise anonymity. Every site the user opens sees the
user's IP address, the cookies of the profile the page runs in, and what
the user does on it. These rules are about what **the browser** sends on its
own, and about keeping one identity from leaking into another.

## Priorities

When two goals conflict, the higher one wins:

1. **Privacy**
2. **Security**
3. **Data integrity**
4. **Performance and resources** ([PERFORMANCE-CONSTITUTION.md](PERFORMANCE-CONSTITUTION.md))
5. **Compatibility** (Workspace, SSO, passkeys, MFA, WebRTC, collaboration)
6. **Comfort**

Security sits below privacy only for features Sydora adds. Sydora never
turns off a protection to save a request: Safe Browsing, certificate
checks, revocation, Certificate Transparency and security updates stay on
(class `security` below). A privacy change that would weaken one of them
is a security decision, not a privacy one, and is made in the security
architecture (`sydora/security/`), not here.

## Principles

1. **Privacy by design and by default.** A new feature that sends data
   ships off, or sends nothing until the user acts.
2. **Local first.** What can be decided on the Mac is decided on the Mac:
   names, colours, avatars, completion, history search.
3. **Minimisation.** Send the least that does the job, to the fewest
   parties, with no identity unless the job needs one.
4. **Purpose limitation.** Data fetched for one purpose is not reused for
   another, nor kept longer than that purpose needs.
5. **No unnecessary network** (defined below, verifiable).
6. **Identity isolation.** A profile's cookies, credentials and caches
   never serve a request made for another profile, or for no profile.
7. **Explicit, revocable consent.** Optional traffic starts only after a
   visible choice, and stops (and its data is forgotten) when undone.
8. **Fail closed.** When Sydora cannot tell whether a request is allowed,
   it does not send it.
9. **No global identifiers.** Sydora creates no installation id, no
   user id, no fingerprint, and sends none of Chromium's.
10. **No silent exceptions.** Google gets no exception the registry does
    not name with a purpose; nor does any other company.
11. **Stable, coherent defences.** No random fingerprints (they make users
    unique and break sites). Protections are Chromium's tested ones.

## What "unnecessary" means

The privacy gate runs the browser through fixed scenarios with no user
action that sends data (clean install, start, idle, workspace switches,
typing in the command bar without confirming). Every request the browser
makes **by itself** in those scenarios is classified in the egress registry:

| Class | Meaning | Allowed by itself? |
|---|---|---|
| `security` | Keeps the user safe: revocation lists, Certificate Transparency, network time for certificate checks, security updates | Yes, without cookies or profile identity |
| `necessary` | A feature the user is using cannot work without it | Yes, with its purpose |
| `optional` | Only after the user turned it on (`consent` names where) | Only with consent |
| `speculative` | Prediction (prefetch, preconnect, DNS prefetch) | Must name purpose and setting |
| `forbidden` | Never without a user action | No |

A request is **unnecessary** when it is not `security` or `necessary`, and
the user did not turn it on. A host that is not in the registry at all fails
the gate: there is no default allow. An `optional` or `speculative` host
fails too unless the run turned its rule on (`privacy_netlog.py
--consented`); the standard scenarios turn nothing on.

## Invariants

Each invariant names its verifier. **[CI]** runs on every pull request;
**[gate]** is the runtime gate (`sydora/dev/privacy-gate.sh`, real traffic in
Chromium's net log, in the CI build job); **[self-test]** runs in
`--privacy-test`; **[review]** is checked by reviewers.

### Search and the command bar

- **PRIV-SEARCH-1** — Remote suggestions are off by default, for new and
  existing libraries (`Settings.privacyDefaults` migrates a library saved
  when they were on by default; a user who turned them on after that keeps
  them). The default engine is not Google; the user picks it
  (Settings › Suchen). Text typed in the command bar but never confirmed
  never leaves the Mac. Verifiers: `privacy_check.py` **[CI]**, the
  sentinel typed character by character in `--privacy-test` **[gate]**,
  defaults and migration **[self-test]**.
- **PRIV-SEARCH-2** — Optional suggestions go only to the engine the user
  picked, without any profile's cookies (`ChromiumFetch.publicResource`),
  never for a typed address, and only for text `QueryEgress` lets out: no
  paths, commands, e-mail addresses or `user@host` targets, phone or card
  numbers, secrets, very long text, or names of the user's own spaces and
  items.
  Icons of typed, unconfirmed rows come only from the local store
  (`FaviconStore.localImage`). Verifiers: `QueryEgressTests` **[CI]**,
  `privacy_check.py` (public callers) **[CI]**.

### Network and identity

- **PRIV-NET-1** — Every request Sydora makes through Chromium names its
  identity: `ChromiumFetch.authenticated(_:as:)` with one profile, or
  `ChromiumFetch.publicResource(_:)` with none. There is no default
  profile. Public fetches carry no cookies, use no HTTP cache, are https
  only and are capped (2 MB in the app, 8 MB in the engine); with a
  current engine they are size-capped before download and do not follow
  redirects (residual risk 2 for older engines). No fetch waits more than
  30 s on any engine (`ChromiumFetch.timeout`). With a current engine an
  authenticated fetch belongs to the requested address's own site, as when
  the user opens it: that site's SameSite=Lax and Strict cookies go with it
  (most logins, GitHub's among them), and another site reached by a
  redirect gets none of those. Verifiers: `privacy_check.py` (callers listed with a
  purpose in `egress.json`) **[CI]**, cross-profile cookie checks against
  the gate's local server **[self-test]**.
- **PRIV-ID-1** — Sydora never asks Google which account is signed in to a
  profile by itself: not on start, hover, workspace switch or timer. The
  check (`GoogleAccounts.check`) is a button (profile card, onboarding),
  uses only that profile's cookies, keeps name and e-mail only (no photo),
  is held in memory until quit, and is forgotten when the user says so or
  the profile is removed. Verifiers: `privacy_check.py` (single
  implementation, listed triggers) **[CI]**, no `accounts.google.com` in
  the net log **[gate]**, request counter **[self-test]**.
- **PRIV-ID-2** — Names, colours and avatars of profiles and spaces are
  local. Organisations stay apart: one profile per organisation, its own
  user-data folder, cookies, credentials and caches. Verifier: the import
  self-test (per-profile isolation) **[CI]**, cookie checks **[self-test]**.
- **PRIV-HOST-1** — In code that can make requests by itself, every
  Google-family host is registered with its file and purpose
  (`egress.json`, `code.google_hosts`). Hosts used only to recognise a page
  or to open a link the user clicked are not network egress. Verifier:
  `privacy_check.py` **[CI]**.

### Chromium

- **PRIV-TEL-1** — Sydora never turns on Chromium reporting or remote
  configuration (variations server, crash upload, metrics, field trials,
  Sync). Verifier: `privacy_check.py` (forbidden switches) **[CI]**.
- **PRIV-CHR-1** — Chromium's own background services that send data are
  off unless they protect the user; each change is measured in the net
  log, never applied blindly as a list of flags. Current controls
  (`ChromiumPrivacy.swift`, `main.swift`) are in the audit below.
  Verifier: `privacy_check.py` (the preferences are applied) **[CI]**, net
  log **[gate]**.
- **PRIV-GATE-1** — The privacy gate is reproducible and keeps only
  sanitized evidence: host names, counts and verdicts, local request paths
  and cookie *names*. No cookie values, headers, bodies, queries or paths
  of real sites. The net log switch exists only in self-test mode, with
  Chromium's default capture mode (no cookies or credentials). The gate
  never uses the everyday profile or real accounts. Verifiers:
  `privacy_check.py` **[CI]**, `sydora/tests/privacy-gate.test.sh` **[CI]**.

## Chromium surface audit

Measured with the privacy gate's net log on Chromium's default settings
(before), then with Sydora's controls (after). "Kept" means a deliberate
decision, not an oversight.

| Surface | Before | Decision | Control |
|---|---|---|---|
| Google account lookup (ListAccounts) | every profile start, with cookies | off for profiles without Google cookies | `enable-features=SkipListAccountsWithoutGaiaCookies,AvoidAutoTriggerListAccountsOnStale` |
| Sign-in to Chromium / Sync | no Sydora UI, prefs default | off | `signin.allowed` false; Sync never enabled (PRIV-TEL-1) |
| Omnibox AI Mode eligibility | every start, `www.google.com/async/folae` with cookies | off | `disable-features=AimEnabled`, `omnibox.ai_mode_settings` |
| Search suggestions (Chromium) | Sydora has no Chromium omnibox | off | `search.suggest_enabled` false |
| Search suggestions (Sydora) | every keystroke to Google | opt-in, engine of choice, no cookies | PRIV-SEARCH-1/2 |
| Telemetry, UKM, metrics | not enabled by Sydora | off | PRIV-TEL-1; `url_keyed_anonymized_data_collection.enabled` false |
| Variations / field trials | not enabled by Sydora | off | PRIV-TEL-1 |
| Crash reporting | not enabled by Sydora | off | PRIV-TEL-1 |
| Privacy Sandbox (Topics, Protected Audience, ad measurement) | Chromium default | off | `privacy_sandbox.m1.*_enabled` false |
| Spelling service (cloud) | Chromium default | off (local spellcheck stays) | `spellcheck.use_spelling_service` false |
| Navigation error suggestions | Chromium default | off | `alternate_error_pages.enabled` false |
| Translation | only when the user asks | kept | — |
| Favicons | Sydora fetched icons of typed text | local only while typing; pages fetch their own icon | `FaviconStore.localImage` |
| Prefetch / preconnect / DNS prefetch | Chromium's standard preloading | kept (performance; pages the user opens or hovers) | `speculative` class, review |
| Component updater (CRLs, CT log list, other components) | at start | kept: security | `security` class; residual below |
| Network time | at start | kept: certificate validity | `security` class |
| Safe Browsing | Chromium default | kept on | never disabled |
| Certificate checks, revocation, CT | Chromium default | kept on | never disabled |
| Engine updates | Sydora's own protocol (ENGINE.md) | kept | — |
| DNS | system resolver | kept | no DoH provider imposed |
| Cookies | per profile | kept; third-party cookie policy is Chromium's | PRIV-ID-2 |
| WebRTC | Chromium's mDNS candidate hiding | kept (calls, Meet) | — |

## Workspace compatibility

Nothing above touches Google's pages: sign-in, SSO, passkeys, MFA, Docs,
Meet, Chat and Calendar run as in Chrome, in the profile the user opened
them in. Sydora does not pretend to be managed Chrome, does not evade
enterprise controls, and adds no Google exception to tracking defences.

## Residual risks

Known, measured, and not yet closed:

1. **ListAccounts with Google cookies.** A profile that signed in to Google
   on the web is still asked by Chromium at start (the feature skips only
   profiles without Google cookies). Closing it needs an engine change:
   do not start `GaiaCookieManagerService` list requests unless an
   identity consumer asks (a Chromium-layer patch, through ENGINE.md).
2. **Public fetch on older engines.** `fetchPublicURL` (no cookies, size
   cap before download) is in the engine layer and needs a new engine
   build. Until then the app uses an off-the-record profile: no profile's
   cookies, but its own in-memory cookie jar shared by public fetches
   until quit; the size cap applies after download; redirects are
   followed (an https fetch could be redirected to http). The
   off-the-record context is made from Chromium's Default profile, which
   loads it if no space uses it.
3. **Component updater.** Chromium's default component list includes
   components that are not security-related. Trimming it needs an engine
   build.
4. **Safe Browsing** runs with Chromium's defaults; the gate does not yet
   assert which protocol it uses.
5. **Not yet covered by the gate:** memory pressure, engine update, real
   Workspace sign-in (needs a test account, never a real one), browsing
   outside Google with two signed-in profiles.

## Relation to other documents

- **Security architecture** ([`sydora/security/STANDARD.md`](../security/STANDARD.md)): owns the
  security controls (Safe Browsing, certificates, updates, the
  distribution guards). This file owns what leaves the Mac; where both
  apply, security controls are never weakened for privacy (see
  Priorities).
- **Performance constitution**: every integration that makes a request
  follows both. Its integration contract asks *what network calls*; this
  file answers *to whom, with which identity, and why*. An integration
  that is off makes no request (dormant = no network).
- **ENGINE.md**: engine-layer privacy patches go through the Chromium
  update protocol.
- **Privacy engine** ([PRIVACY-ENGINE.md](PRIVACY-ENGINE.md), request and
  cosmetic filtering): owns what pages load from third parties. This file
  owns what the browser sends by itself; the filter engine's own list
  updates are requests the browser makes by itself and are registered in
  `egress.json` like any other.

## Changing these rules

A new request the browser makes by itself is a change to this file and to
`egress.json` in the same pull request, with the net log before and after
(`sydora/dev/privacy-gate.sh --report-only`). Loosening a rule needs the
owner's explicit yes.
