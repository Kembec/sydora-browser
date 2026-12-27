# Sydora Privacy Engine (RF-004)

Status of the network and cosmetic filtering work: what was evaluated,
what exists and is tested, what was measured, and what is blocked.

Short version: the filtering core is Brave's `adblock` crate (adblock-rust),
wrapped by a new Sydora crate, [`sydora/privacy`](../privacy), that verifies
signed filter-list updates, keeps the last-known-good engine on any failure,
applies Balanced / Strict / Custom policies with per-site exceptions, and
keeps the counters a Shield UI needs. The app links it
([`sydora/privacy-ffi`](../privacy-ffi)), offers it in Settings and in the
Site Control Center, and hands it to the engine. **It takes effect with the
first engine built with this layer** ("Engine integration" below); with an
older engine the app says that it blocks nothing.
Nothing here makes Sydora immune to tracking or ads; filter lists are an
arms race and lose sometimes.

The security control for this work is SEC-PRIVENG-1 in
[`sydora/security/STANDARD.md`](../security/STANDARD.md); this document is
the design and evidence behind it.

Constraints this design keeps:

- Not built on Manifest V3 (`declarativeNetRequest`). The engine decides
  every request itself, inside the browser.
- No TLS interception, no root certificates, no proxy: decisions are made
  on the request's URL, type and initiator, which Chromium already knows.
- Filter lists and scriptlets are untrusted input.
- List updates are signed, size- and hash-checked, protected against
  rollback and freeze, and independent of Chromium releases.
- Compilation happens off the critical path; startup loads a compiled,
  hashed cache.

## 1. Evaluation of adblock-rust

Checked on 2026-12-08.

| | Finding |
|---|---|
| Crate / version | `adblock` **0.13.6**, released 2026-11-17 (latest on crates.io) |
| Source | github.com/brave/adblock-rust; used in production by Brave |
| License | **MPL-2.0** (see "License" below) |
| Release cadence | 13 releases in 2026: 0.12.1 (Jan 8), 0.12.2–0.12.5 (Apr–May), 0.12.6 and 0.13.0 (Jul 9), 0.13.1–0.13.3 (Jul–Aug), 0.13.4–0.13.5 (Oct 28), 0.13.6 (Nov 17). Last push to the repository 2026-12-07. Not archived. |
| Security advisories | RustSec advisory database (commit `35cac1c5`, 2026-12-08): no advisory for `adblock` itself. `cargo audit` (0.22.1) over this crate's committed `Cargo.lock` (97 packages): **0 vulnerabilities, 0 warnings** (unmaintained/unsound). Holding every transitive crate 14 days back would have pulled in 4 advisories (serde_json, curve25519-dalek; see "Dependency pins"). GitHub security advisories for the repository: none published. |
| Dependencies | With the features used here (`embedded-domain-resolver`, `full-regex-handling`, `css-validation`; default `single-thread` off): 15 direct, 74 distinct transitive crates (56 without `css-validation`). Notable: `regex`, `flatbuffers` 25.12, `idna`/ICU, `psl` (public suffix list compiled in), `cssparser`/`selectors`. |
| `unsafe` | No `#![forbid(unsafe_code)]`. Hand-written: 2 `unsafe` blocks in `src/flatbuffers/unsafe_tools.rs` (reinterpreting FlatBuffer vectors as slices, guarded by alignment/size asserts) and `unsafe impl Send for RegexManager`. The rest (73 occurrences) is generated FlatBuffers code. About 15,400 lines of Rust in `src/`. |
| Compiled-cache caveat | `Engine::deserialize` checks its bytes with SeaHash (not cryptographic) and, for a file written by the **same** crate version, **skips FlatBuffer verification** before the unsafe slice reads above. Its docs say a local rewrite of the file is outside its threat model. Sydora therefore wraps the cache with a SHA-256 and only loads caches it wrote itself (see 2c, and the open issue in 4). |
| Toolchain | No `rust-version` is declared; the repository's own toolchain file says 1.100. **0.13.6 does not build with Rust 1.85.1** (the Homebrew rustc on the build machine): 15 errors, let-chains (stable in 1.88) and `is_multiple_of` (1.87). 0.12.x fails on 1.85 the same way. Builds cleanly with **1.88.0**, which `sydora/privacy/rust-toolchain.toml` pins. |
| macOS arm64 build | OK with 1.88.0: debug ~35 s, release (thin LTO, 1 codegen unit) ~70 s for the whole dependency tree, on a loaded machine. |
| Features that matter | Network rules with `$third-party`, `$domain`, types, `$important`, `@@` exceptions, `$badfilter`, `$removeparam`, `$redirect` (only with registered resources), `$csp`; hostname and generic cosmetic rules, procedural filters and `:style()` (validated); scriptlets (only from registered resources, with a permission mask); serialization. **Not supported**: `$popup` (2,767 EasyList lines, left to the browser), AdGuard `#%#` JavaScript rules, HTML filtering (`##^`), CNAME uncloaking (no API; see 4.3). |

### License

MPL-2.0 is file-level copyleft. For Sydora (MIT):

- Linking adblock-rust into the MIT app is allowed: MPL-2.0 §3.3 lets a
  "Larger Work" combine MPL files with code under other licenses, and
  Sydora's own files stay MIT.
- The obligation applies to adblock-rust's **files**: distributing Sydora
  binaries means telling recipients where the source of those files is
  (§3.2; a link to the exact crate version and its repository in the
  app's credits and `NOTICE` is enough when the files are unmodified),
  and keeping their license notices.
- Any change to an adblock-rust file is MPL-2.0 and must be published as
  source. Rule: use the crate unmodified from crates.io (pinned `=0.13.6`);
  fixes go upstream first.
- Filter lists are separate works with their own licenses (EasyList and
  EasyPrivacy: GPLv3 or CC BY-SA 3.0, at the user's choice). They are data
  the browser downloads, not code linked into it; if Sydora re-hosts them
  (see Filter Lifecycle), the mirror keeps their headers and attribution.
- The root `NOTICE` names both; the app's credits still have to.

### Verdict: **adopt, with conditions**

Mature, maintained, used at scale by Brave, fast in our measurements,
no known advisories, Rust (memory-safe apart from the small, reviewed
FlatBuffer core). Conditions:

1. Toolchain: Rust ≥ 1.88 for this crate (pinned). If it is built inside
   the Chromium tree, Chromium's own Rust toolchain must be ≥ 1.88 too.
2. MPL-2.0 compliance as above; no local patches to adblock-rust files.
3. `css-validation` on (it refuses selectors that try to break out of the
   generated style rule, and `url(`/`image-set(`/escapes/comments in
   `:style()`); the crate adds its own `:style()` check on top.
4. Compiled caches are loaded only when Sydora's SHA-256 matches, and only
   from a process that wrote them (no deserializing bytes produced by a
   less trusted process until adblock-rust offers a verified load).
5. Exact pins (`=`) and a committed `Cargo.lock`; `cargo audit` on every
   bump; each adblock-rust bump reviewed (its release notes and the
   `unsafe` module) and re-benchmarked.
6. Rule text (for "which rule blocked this") off in the default engine; it
   costs +9.3 MiB and ~2x cache size (measured below).

## 2. What exists: `sydora/privacy` (crate `sydora-privacy`)

Standalone Cargo package (`[workspace]` of its own), MIT, `#![forbid(unsafe_code)]`,
exact pins: `adblock =0.13.6`, `ed25519-dalek =3.0.0`, `sha2 =0.11.0`,
`serde =1.0.229`, `serde_json =1.0.157`; `Cargo.lock` committed.

**Dependency pins.** The security standard (`sydora/security/STANDARD.md`,
SEC-DEP-1) asks for releases at least 14 days old. Every direct pin
meets it (adblock 0.13.6 is from 2026-11-17). In the lockfile, transitive
crates were held to releases from before 2026-11-24 (arrayvec 0.7.8,
block-buffer 0.12.1, memchr 2.8.3, psl 2.1.262, rustc-hash 2.1.3), with
two exceptions taken on purpose because the older versions have RustSec
advisories: `serde_json` 1.0.157 (2026-12-07; fixes RUSTSEC-2026-0649,
-0650 — stack overflow parsing untrusted input — and -0659) and
`curve25519-dalek` 5.1.0 (2026-11-29; fixes RUSTSEC-2026-0620, an AVX-512
backend bug that doesn't apply to arm64). `cargo audit` on the committed
lockfile: 0 vulnerabilities, 0 warnings. `psl` carries the public suffix
list as data; its version is the list's date, so it should move on a
schedule (a stale suffix list misjudges first/third party for new suffixes).

```sh
cd sydora/privacy                          # rust-toolchain.toml selects 1.88.0
cargo test                                 # 27 tests; real-list tests skip without lists
SYDORA_PRIVACY_LISTS=/path/to/lists cargo test   # folder with easylist.txt, easyprivacy.txt
cargo run --release --bin bench -- /path/to/easylist.txt /path/to/easyprivacy.txt [--rule-text]
cargo run --bin gen-corpus > fixtures/corpus.tsv # regenerates the corpus byte for byte
```

| Module | What it does |
|---|---|
| `manifest` | Signed manifest envelope `{key_id, payload, signature}`; Ed25519 (`verify_strict`) over the **exact payload bytes** (no re-serialization). Manifest: `list_id`, `sequence`, `sha256`, `size`, `published_at`, `expires_at`, unknown fields refused. Trusted keys by id (rotation), weak keys refused. |
| `lifecycle` | `FilterLifecycle`: per-list slots, verify → validate → compile → store → swap; last-known-good on any failure; `status()` reports `Current` / `LastKnownGood{failure}` / `Stale{lists}` / `Unprotected{failure}`; restore at startup re-verifies every stored list and uses the compiled cache only if it was built from exactly those list versions. `MemoryArchive` and `DirArchive` (atomic writes). Panics inside adblock-rust during compile are caught (with `panic = "unwind"`). |
| `engine` | `PrivacyEngine`: `compile`, `check(url, source_url, type, profile) -> Decision {block, exception, redirect, rewritten_url, filter, exception_filter, third_party, reason}`, `cosmetic(page_url, profile)`, `generic_selectors(classes, ids, exceptions)`, `to_cache` / `from_cache`, `list_stats`. |
| `policy` | `Balanced` (EasyList + EasyPrivacy, third-party only), `Strict` (adds a `sydora-strict` list slot, blocks first-party matches too), `Custom` (lists + switches); `SiteExceptions` per profile (host and its subdomains, bounded at 10,000). |
| `shield` | `ShieldCounters`: per-tab, per-site, per-profile counts and reasons, bounded (64 hosts/rules per tab, 2,000 sites per profile). |

### 2a. Filter lifecycle checks (all tested)

In order, for every update; any failure leaves the active engine untouched
and is recorded for `status()`:

1. Envelope ≤ 64 KiB, JSON, known `key_id`, signature valid (strict).
2. Manifest: right `list_id` for the slot, valid hex digest, declared size
   ≤ per-list limit (16 MiB; EasyList is 2.1 MB), validity window ≤ 30
   days (a far-future expiry would defeat freeze detection), not published
   more than 1 h in the future, **not expired** (freeze / stale replay).
3. **Rollback**: `sequence` lower than the last accepted → refused; same
   sequence with other content → refused; same sequence and hash → no-op.
   The accepted sequence survives restarts (re-read from the signed
   envelope in the archive).
4. Total size of all lists ≤ 48 MiB.
5. Content: length ≤ limit and == declared size (checked before hashing),
   SHA-256 matches, UTF-8, no NUL.
6. Sanity: at least `min_rules` rules, parse-error ratio ≤ 5 % (measured:
   EasyList 0.009 %, EasyPrivacy 0.005 %). This catches publisher mistakes,
   not attackers: the signature is what stops a forged list.
7. Recompile from the new list plus every other accepted list, each
   re-read from the archive and **re-verified against its manifest**
   (disk rot or tampering → `ArchiveCorrupt`, last-known-good stays).
8. Store, then swap the `Arc<PrivacyEngine>`.

Stale: once an active list passes its `expires_at` with no newer signed
manifest, `status()` says `Stale` and names the lists; filtering continues
with them. `Unprotected` only happens when no list has ever verified, and
it is reported with the failure, never silent.

Tests (`tests/lifecycle.rs`): valid update; hash mismatch (bit flip) →
last-known-good; rollback (lower and equal sequence) → refused; expired →
refused, and active list later reported stale; oversized list (honest and
lying manifest) → refused before hashing; non-UTF-8, NUL, no rules, mostly
errors → refused; wrong key, edited payload, unknown key id, wrong list,
unknown slot, over-long validity, future publication, garbage and oversized
envelopes, unknown manifest fields → refused, and `Unprotected` with the
reason when nothing ever verified; archive rot caught on recompile; restore
from disk with and without a matching compiled cache, rollback protection
after restart, edited list file on disk dropped and reported; compiled
cache bit flip / truncation / version mismatch refused. The keys are
generated in the test run; there is no key in the repository.

### 2b. Engine and policy (tested)

`tests/engine.rs` uses `fixtures/test-list.txt`, a list written for the
tests (`.example` hosts). `tests/real_lists.rs` runs against the real
EasyList and EasyPrivacy when `SYDORA_PRIVACY_LISTS` points at them; each
expectation cites the list rule it relies on. Covered:

- Blocks known ad and tracker requests from the real lists (Google Tag
  Manager, Google Analytics, Facebook pixel script, Hotjar,
  `unpkg.com/web-vitals`, third-party Sentry CDN, DoubleClick GPT,
  AdSense, AppNexus, Amazon `apstag.js`), with the matching rule kept.
- Leaves developer traffic alone, as the lists stand today: GitHub assets,
  avatars and API, docs.rs, `fonts.googleapis.com` CSS (it only appears in
  another site's `$csp` rule), `fonts.gstatic.com`, jsDelivr lodash, unpkg
  React, cdnjs.
- List exceptions (`@@…apstag.js$domain=…time.com…` on time.com), a
  Sentry CDN exception on an allowed site, `$generichide` on github.com.
- First party: `github.com/_private/browser/stats` (EasyPrivacy) is
  allowed under Balanced (`FirstPartyAllowed`) and blocked under Strict;
  `$important` blocks first-party even under Balanced.
- Site exceptions override blocking and cosmetic filtering for that site
  (and its subdomains) in that profile only.
- Hostile lines are data: `##+js(...)` parses but produces no script (no
  scriptlet resources are registered; `injected_script` is empty and the
  crate's `Cosmetic` has no script field); AdGuard `#%#` JavaScript is
  refused by the parser; `:style(background:url(javascript:…))` and a
  selector that closes the rule block (`.x{} body{…}`) are refused by
  css-validation; `$redirect=../../../etc/passwd` blocks without serving
  anything. There is no code path in this crate that executes,
  evaluates or injects list content.

Scriptlets, if Sydora adds them (Scriptlet Engine, below), are an engine
concern: an injector in the page's isolated world (the content-script
world) receives a scriptlet **name from Sydora's own signed resource
bundle** plus JSON arguments, never text from a list, and inserts that
vetted script into the page at document start. Scriptlets that neutralize
page code must run in the page's main world, with the page's own
privileges and no more; the isolated world is where the decision and the
arguments live, not a sandbox for the scriptlet itself. Privileged
scriptlets (cookies, `trusted-*`) stay off for downloaded lists
(adblock-rust's permission mask, default: none).

### 2c. Compiled cache

`to_cache()` = magic `SYDPRV01` | meta length | meta JSON (adblock-rust
version, rule-text flag, list ids + sequences + SHA-256) | SHA-256 of the
engine bytes | adblock-rust's serialized engine. `from_cache()` refuses a
bad header, another adblock-rust version (recompile instead) or a SHA-256
mismatch **before** adblock-rust sees the bytes.

## 3. Measurements

Machine: Apple M3 Pro (11 cores: 5 performance + 6 efficiency), 18 GiB,
macOS 26.6.2; rustc 1.88.0, release profile (thin LTO, 1 codegen unit);
benchmark run with `nice -n 15`. **The machine was busy** (other builds;
load average 28–36 during every run), so these are numbers under
contention, not best case. Date: 2026-12-08.

Lists fetched 2026-12-08 21:33 UTC from easylist.to (not committed):

| List | Version header | Bytes | Lines | Network rules | Cosmetic rules | Ignored | Parse errors |
|---|---|---|---|---|---|---|---|
| EasyList | 202612082130 | 2,149,601 | 82,171 | 54,230 | 24,889 | 3,045 (incl. 2,767 `$popup`) | 7 (0.009 %) |
| EasyPrivacy | 202612082127 | 1,528,036 | 57,781 | 56,954 | 45 | 779 | 3 (0.005 %) |

Both lists together. "Final" is the committed `Cargo.lock`; three earlier
runs used a lockfile with newer patch releases of a few transitive crates
(see "Dependency pins") and are given as a range. `--rule-text` keeps each
rule's text so decisions can name it.

| Metric | Final | Final + rule text | Earlier runs (3, no rule text) | Earlier, rule text (1) |
|---|---|---|---|---|
| Validate (`list_stats`, both lists) | 36.0 ms | 49.0 ms | 26.7–40.7 ms | 30.7 ms |
| Compile (parse + build), min / median of 5 | 84.6 / 95.7 ms | 93.6 / 104.9 ms | 60.1–102.0 / 61.9–103.4 ms | 70.5 / 75.5 ms |
| Serialize | 7.6 ms | 13.6 ms | 4.7–9.2 ms | 9.6 ms |
| Compiled cache size | 6,241,609 B (5.95 MiB) | 11,107,128 B (10.59 MiB) | same | same |
| Cold load: read + SHA-256 + deserialize, median of 20 | 8.98 ms | 13.77 ms | 6.79–11.05 ms | 15.12 ms |
| … of which SHA-256 | 5.06 ms | 7.82 ms | 3.36–6.15 ms | 7.42 ms |
| Cold load in a fresh process, median of 3 | 8.05 ms | 11.46 ms | 7.40–10.89 ms | 16.39 ms |
| **Resident memory after load** (fresh process, RSS delta) | 13.1 MiB | 22.4 MiB | 13.1 MiB | 22.4 MiB |
| Decision latency, Balanced: p50 / p95 / p99 | 4.1 / 7.2 / 13.4 µs | 3.7 / 6.5 / 10.0 µs | p50 3.3–4.0, p95 5.5–6.6, p99 6.8–8.0 µs | 5.0 / 8.8 / 17.7 µs |
| Decision latency, Strict: p50 / p95 / p99 | 4.6 / 8.1 / 13.3 µs | 4.9 / 8.5 / 13.4 µs | p50 3.2–4.4, p95 5.4–8.2, p99 6.5–16.2 µs | 4.2 / 7.2 / 9.3 µs |
| Decision latency, max (single outlier) | 181 µs | 788 µs | 92–1,775 µs | 203 µs |
| Cosmetic (hostname resources per page): p50 / p99 | 123 / 264 µs | 103 / 177 µs | 69–122 / 125–189 µs | 79 / 129 µs |

Load average during the final runs: 20–21 (11 cores); earlier runs: 28–36.

Notes on method:

- Decision latency is `PrivacyEngine::check` end to end (URL parse,
  public-suffix lookup, policy, adblock-rust match), timed per call with
  `Instant` over 20 passes of the corpus (52,440 samples) after a warm-up
  pass, single thread. It excludes the Chromium-side cost of reaching the
  engine (IPC/thread hop), which the integration will add.
- Memory is the resident-set growth of a fresh process loading the cache
  (measured with `ps`), after the cache bytes are freed.
- The maxima (up to 1.8 ms) are single outliers on a loaded machine; p99
  is the figure to plan with. Run-to-run spread is large (compile 60–105
  ms) because of the load; budgets below use the worst run.
- Cosmetic: on average 405 selectors per page came back for the corpus'
  pages, almost all generic (non class/id) selectors that adblock-rust
  returns for every host.

Synthetic corpus (`fixtures/corpus.tsv`, 2,622 requests from 150 page
visits on 12 sites: developer sites, ad-funded publishers, web apps; their
own assets and APIs, public CDNs, and well-known ad/analytics hosts):

| Policy | Blocked | First-party allowed | List exception | No match |
|---|---|---|---|---|
| Balanced | 606 | 17 | 6 | 1,993 |
| Strict | 623 | 0 | 6 | 1,993 |

**These counts are not real-world blocking rates.** The mix of requests
was invented to exercise the engine; it says nothing about how much of a
real browsing session would be blocked.

## 4. Target architecture

| Component | Status | What it is |
|---|---|---|
| Network Filtering | **BUILT AND TESTED** on Chromium 159.0.8154.59 (4.1); in effect once the 159.0.8154.113 engine with this layer is pinned | adblock-rust decisions per request, normal and private windows. |
| Tracker Protection | **IMPLEMENTED-IN-CRATE** (list-based), CNAME uncloaking **DESIGNED** (4.3) | EasyPrivacy through the same engine. Cookie/storage partitioning stays Chromium's. |
| Cosmetic Filtering | **BUILT AND TESTED** on Chromium 159.0.8154.59 (4.2); in effect once the 159.0.8154.113 engine with this layer is pinned | Selectors, generic lookup, procedural rules, `:style` checks. |
| Scriptlet Engine | **DESIGNED** only (2b) | Off: no resources registered. Needs Sydora's own signed scriptlet bundle and the engine injector. |
| Fingerprint Protection | **NOT STARTED** | Needs Blink changes (canvas/audio/WebGL noise, API surface reduction) in the engine; not a list feature. |
| Filter Lifecycle | **IMPLEMENTED-IN-CRATE** (verification, rollback/freeze, last-known-good, archive, cache); updater and list mirror **DESIGNED** (4.4) | |
| Privacy Policy Engine | **IMPLEMENTED-IN-CRATE** (Balanced/Strict/Custom, per-profile site exceptions); the app uses Balanced, with an on/off switch and site exceptions (4.5) | Strict's extra list (`sydora-strict` slot) is not chosen yet. |
| Local Privacy Insights | **IMPLEMENTED-IN-CRATE** (bounded counters, 4.5); the app shows blocked requests per site | Local only, never sent. |

### 4.1 Engine integration and the blocker

**Status: built and tested, not in the pinned engine.** The first engine with
this layer, `engine-159.0.8154.59-2a9df2170e12`, blocked and hid ads on real
pages (`PERFORMANCE.md`, "Content blocker on real pages"). `engine.lock` pins
the newer Chromium 159.0.8154.113, whose engine was built without this layer:
the blocker takes effect when `engine-159.0.8154.113-2a9df2170e12` is built
and pinned. The Swift app cannot filter by itself: every request path is
inside the Chromium framework, so blocking needs a hook in the Chromium layer
and the filter callable from it. With an engine that lacks
`+[OACEngine setRequestFilter:]` the app says that it blocks nothing.

**Which interface.** `ContentBrowserClient::WillCreateURLLoaderFactory`,
the browser-process hook that lets an embedder put a proxy in front of
every `URLLoaderFactory` handed to a frame, worker or service worker
(navigation, document and worker subresources, service-worker scripts,
prefetch). It is what Chrome's own webRequest uses and what Brave uses for
its request blocking. A proxy sees every request's URL, destination
(type), initiator and frame before it reaches the network service, and can
fail it (`net::ERR_BLOCKED_BY_CLIENT`), redirect it or rewrite the URL,
without TLS interception. WebSockets are a separate path
(`ContentBrowserClient::CreateWebSocket`) and need the same check.

Considered and not chosen as the main path:

- `ContentBrowserClient::CreateURLLoaderThrottles`: browser-side throttles
  run for navigations and browser-initiated loads, not for renderer
  subresources (those get renderer-side throttles, in the wrong process
  for the engine).
- `WillCreateURLLoaderRequestInterceptors`: navigation requests only.
- `components/subresource_filter`: Chrome's ruleset format and renderer-side
  matching, a subset of filter syntax, no cosmetic filtering, activation
  tied to Safe Browsing lists. Not a general filter engine.
- The existing navigation throttle: covers documents and frames only; can
  serve as a first step for `$document`/`$subdocument` blocking.

**Where it plugs in.** `sydora::g_url_loader_factory_hook`
(`engine/chromium/hooks/sydora_engine_hooks.h`), called by one apply.sh
`edit(...)` in `ChromeContentBrowserClient::WillCreateURLLoaderFactory`,
after Chrome's own proxies (extensions' webRequest included) and before
`MaybeSetTargetNetwork` (same anchor text in 158.0.8127.88,
159.0.8154.59 and 159.0.8154.113), with a done marker so a moved anchor fails the apply. The
proxy is `engine/chromium/sydora/request_filter.mm`, installed in
`SydoraEngineMain` before `ChromeMain`. It is appended for navigations of
frames inside a page (never a top-level page), document and worker
subresources and service-worker scripts and fetches, in every profile:
an off-the-record profile (private windows) gets the same proxy. Downloads,
prefetch, DevTools and requests of Chrome's own pages and extensions are
not filtered. A blocked request completes with `net::ERR_BLOCKED_BY_CLIENT`
and never reaches the network service; nothing is decrypted, redirected or
rewritten.

**The contract.** `App/Sources/SydoraCore/include/SydoraRequestFilter.h`,
plain C: a struct (size-prefixed, so a newer filter can tell an older
engine) with the URL, the destination mapped from
`network::mojom::RequestDestination`, the top frame's and the initiator's
origins and whether the profile is off the record; the filter answers
allow or block. The app registers `sydora_privacy_filter` with
`+[OACEngine setRequestFilter:]` before the message loop
(`App/Sources/Sydora/PrivacyShield.swift`).

**Threading.** The proxies are bound on one background sequence
(`base::ThreadPool`, user-blocking), never the UI thread, and the filter
runs there. The Rust side takes a read lock and an `Arc` of the active
engine per request and never waits for a load; loads compile or read the
cache on a background queue of the app and swap the engine in. One engine
serves every profile (same lists). Requests that arrive before the lists
are loaded (the cache loads in ~10 ms, before pages usually start) pass and
are counted as `unfiltered` in the stats; making them wait with a short
cap is a later refinement.

**Redirects and WebSockets.** An allowed request can still be redirected to
an ad server, so `redirect_guard.mm` stands between the loader and its
client and asks the filter again for every new address; a blocked one ends
as the first request would have. WebSockets don't go through a loader
factory: a second hook, `g_web_socket_hook`, is called in
`ChromeContentBrowserClient::CreateWebSocket` and answers a blocked one with
the same error. That question is asked on the UI thread (a few µs, and
rare). A blocked image or frame also asks Blink to collapse its element.

**Linking Rust.** Neither of the two options considered first (a GN
`rust_static_library` in Chromium's tree, or a cargo `.a` linked into the
framework next to Chromium's own Rust) was needed. The crate's C ABI
(`sydora/privacy-ffi`) is linked into the **app**, in one static library
with the core (`sydora/rust`, `sydora/scripts/build-rust.sh`), and the
engine calls it through the function pointer it is given. So: no Rust in
the Chromium build and no second Rust standard library in the framework
(the app and the framework are separate images), list and engine updates
need no Chromium rebuild, and the crate keeps `panic = "unwind"`: every
FFI entry point catches panics, and a panic lets the request through and
counts it rather than crashing the browser. Lists are parsed in the browser
process; a sandboxed compile stays the open issue it was (adblock-rust has
no always-verifying load).

**Not covered.** WebSockets of shared and service workers (they have no
frame to judge them by); pages in Safari's engine (WebKit); scriptlets
(2b). Requests of downloads, prefetch, DevTools and Chrome's own pages are
let through on purpose.

### 4.2 Cosmetic filtering in pages

**The contract.** `App/Sources/SydoraCore/include/SydoraCosmeticFilter.h`,
plain C like the request filter's. The engine
(`engine/chromium/sydora/cosmetic_filter.mm`) knows nothing about lists: it
runs, in an isolated world of each document, the script the app hands it,
and later asks that script what is new. The app's side is
`sydora/privacy-ffi/src/cosmetic.rs`; the script is one fixed file,
`src/cosmetic.js`, called with the page's data as JSON.

1. When a frame's document commits, `document_script` answers with the
   script and the site's hide selectors and procedural rules. The script
   adds a constructed style sheet (`adoptedStyleSheets`), which no page
   policy (CSP) refuses and which exists before the page has a root element.
2. A `MutationObserver` in the isolated world collects classes and ids. The
   engine asks for them when the document is parsed, when it stops loading
   and after user interaction, with pauses that grow from 250 ms to 4 s and
   then stop: an idle page causes no wakeups, a hidden one isn't asked.
3. `report`, off the main thread, answers with the generic selectors those
   names need, unless `$generichide` applies.

**What list text can do.** It reaches the page as selectors, as `:style()`
declarations the crate checked, or as arguments of the procedural operators
in `cosmetic.js`. It never becomes script; a selector with a brace is
dropped, and a rule the script doesn't know is skipped on its own. What the
page reports is untrusted as well: size-limited, parsed as JSON, and used
only to look names up.

A frame counts as part of the page it is in: excepting a site also leaves
its embedded frames alone. Chrome's own popup windows get the request
filter but no cosmetic filter.

Known limit: adblock-rust hands `:has-text()` inside `:has()` over as plain
CSS, which no browser accepts; those rules do nothing. In the lists of
2026-12-24 that is 70 of the 1,565 rules that apply to the 266 sites with
procedural rules in EasyList; every other one was accepted by Chrome.

Tests: `tests/cosmetic.rs` (the C interface: hostile lines, exceptions,
malformed reports) and `tests/cosmetic_page.mjs` (the script in a headless
Chromium-based browser, on a page with the strictest CSP).

Measured on 2026-12-24 with that day's lists (84,917 + 57,184 rules), Apple
M3 Pro, release build, six well-known sites 200 times each, load average
3–5: `document_script` p50 87 µs, p99 112 µs, max 235 µs; `report` with 306
names p50 18 µs, p99 24 µs; 24 KB of script for a typical news page. The
engine-side cost is measured with the engine build.

### 4.3 CNAME uncloaking

Trackers hide behind a first-party subdomain whose DNS CNAME points to the
tracker. Detecting it needs the CNAME chain of the request's host at
request time: Chromium's host resolver, through the profile's
`network::mojom::NetworkContext::ResolveHost`, can return the DNS aliases
of a host (the secure-DNS settings apply). adblock-rust 0.13.6 has **no
CNAME API**; uncloaking means checking the request a second time with the
canonical host substituted (what Brave does). Costs: a resolver lookup per
first-party subdomain (usually a cache hit, since the request itself is
resolving it) and a second `check` (~3–5 µs measured). Feasible after 4.1;
not possible before it.

### 4.4 List distribution

EasyList and EasyPrivacy are not signed upstream. Sydora mirrors them: a
CI job fetches the lists over HTTPS, applies the same sanity checks, bumps
the sequence, writes the manifest and signs it with a **list-signing key**
(separate from the app release key; public keys with ids pinned in the
app, two at a time for rotation), and publishes list + envelope. Validity
windows of a few days (EasyList itself says "Expires: 4 days") make a
withheld update visible as `Stale` within days. The client updater (app or
engine side) downloads at most the declared size and hands bytes to
`apply_update`; list updates are independent of Chromium releases.

### 4.5 Sydora Shield

**In the app.** Settings › General has the switch and the list of excepted
sites; the Site Control Center has the switch for the current site, and how
many requests were blocked there since the launch. An exception covers a
host and its subdomains. It is saved with the settings, except when made in
a private window: then it is kept in memory and forgotten, like that
window's counts, with the last private window. Without lists, or with an
engine that has no filter, both places say that nothing is blocked. Checks:
`--selftest --blocker-test` (`SelfTestContentBlocker.swift`).

**Data the crate exposes for more.**

Everything is local and in memory; per-site counts are browsing history
and are cleared with history.

```json
{
  "protection": {"state": "current"},
  "lists": [{"list_id": "easylist", "sequence": 412, "expires_at": 1800345600}],
  "last_failure": null,
  "profile": {"profile_id": "default", "policy": "balanced",
              "site_exceptions": ["example.com"]},
  "tab": {
    "site": "news.example",
    "counts": {"checked": 212, "blocked": 41, "list_exceptions": 2,
               "site_exceptions": 0, "first_party_allowed": 3},
    "blocked_hosts": [["securepubads.g.doubleclick.net", 12]],
    "reasons": [["||doubleclick.net^", 12]],
    "truncated": false
  },
  "site_totals": {"checked": 1890, "blocked": 377},
  "profile_totals": {"checked": 50211, "blocked": 7120}
}
```

`protection.state` is one of `current`, `last_known_good` (with the
failure), `stale` (with the lists), `unprotected` (with the failure, if
any); the UI shows anything but `current`. `reasons` is empty unless rule
text is kept; the proposal is to keep it off and rebuild a rule-text
engine on demand when the Shield panel or DevTools asks why. Per-decision
fields (`reason`: `blocked`, `list_exception`, `site_exception`,
`first_party_allowed`, `no_match`, `invalid_url`) are what a DevTools
"blocked by Sydora" column would show.

### 4.6 Performance budget (proposal, from the measurements above)

| Budget | Value | Measured (worst run, loaded machine) |
|---|---|---|
| Decision per request, p99, engine only | ≤ 25 µs | 17.7 µs (rule text), 16.2 µs (without) |
| Decision per request, p50, engine only | ≤ 10 µs | 5.0 µs |
| Startup load of the compiled cache, off the main thread | ≤ 25 ms | 16.4 ms (rule text), 10.9 ms (without) |
| Compile after an update, background | ≤ 250 ms (incl. validation) | ~154 ms (105 ms compile + 49 ms validate, rule text) |
| Resident memory per engine (shared by profiles with the same lists) | ≤ 20 MiB | 13.1 MiB (no rule text) |
| Compiled cache on disk | ≤ 8 MiB | 5.95 MiB (no rule text) |
| Cosmetic lookup per navigation | ≤ 0.5 ms | 0.26 ms p99 |

Once the hook exists, the same budget is measured end to end in the
browser (including the thread hop), and recorded in `PERFORMANCE.md`.

## 5. What remains, and why

| Item | Blocked on |
|---|---|
| Filtering in effect in Sydora | An engine for Chromium 159.0.8154.113 with this layer (`engine-159.0.8154.113-2a9df2170e12`), pinned in `sydora/engine.lock`. |
| Newer lists | The pinned ones are `privacy-lists-20261224-1721`; the next ones come from `sydora/scripts/update-privacy-lists.sh`, and publishing them is the owner's step. |
| Empty gaps on some sites | A site's own box keeps the ad's height and EasyList names no such box. Closed for rpp.pe and larepublica.pe by Sydora's own rules (`sydora/privacy-ffi/src/sites.txt`, part of the library); elpais.com still has empty ad columns, and other sites may too. |
| Scriptlets | A signed resource bundle of Sydora's own (2b). Sites that serve ads from their own player, such as YouTube's video ads, need them. |
| CNAME uncloaking | A resolver call per request (4.3). |
| Fingerprint protection | Blink changes in the engine; separate work. |
| Signed list mirror and updater | A list-signing key, a CI job and the client download path (4.4). Until then lists ship with the app, mirrored as release assets and pinned by size and SHA-256 in `sydora/privacy-lists.json` (fetched at build time like the engine), and get older between releases. |
| Strict and Custom policies in Settings | A choice of lists for Strict. |
| Compile in a sandboxed process | adblock-rust has no always-verifying load (4.1, open issue). |
