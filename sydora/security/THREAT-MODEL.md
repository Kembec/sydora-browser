# Sydora threat model

What Sydora defends, against whom, and which control answers each threat.
Controls are in [`controls.json`](controls.json) and
[`STANDARD.md`](STANDARD.md); `sydora/scripts/check-security-standard.sh`
fails when a threat below has no control. Reviewed when a feature adds an
entry point (a local port, a new permission, a new data flow), and at least
with every Chrome milestone.

**Assets.** Cookies and sessions (signed-in tabs), saved passwords and
cards, browsing history and the library, the contents of open pages, the
release key and the update channel, the user's files (reachable through
`file:` and agents).

**Trust boundaries.** Web content (renderers, sandboxed) · extensions ·
Sydora's Swift layer and Chromium's browser process · local processes of
the same user · AI clients and their providers · GitHub (source, CI,
releases) · Google (Chrome releases, VersionHistory).

### T-PAGE — malicious or compromised web pages

Exploits against the renderer, cross-site leaks, abuse of local endpoints
from page JavaScript (fetch to 127.0.0.1, DNS rebinding). Sydora's own
exposure: engine patch lag (Chrome fixes Sydora's engine lacks), switches
that weaken isolation, local HTTP servers. Controls: SEC-PROC-1, SEC-NAV-1,
SEC-CHR-1, SEC-AI-4, SEC-ENG-1, SEC-PRIVENG-1.

### T-EXT — extensions

A malicious or compromised extension (including the built-in one, which has
`<all_urls>`) reading pages or injecting into them. Controls: SEC-EXT-1.

### T-SUPPLY — compromised dependencies

An npm package run with `@latest`, an unpinned GitHub Action, a poisoned
filter list, an engine binary that is not the one reviewed. Controls:
SEC-DEP-1, SEC-AI-5, SEC-ENG-1, SEC-PRIVENG-1.

### T-LOCAL — other processes of the same user

macOS protects the keychain item from other apps, so the realistic attack
is to make Sydora decrypt for them: relaunch it with
`--remote-debugging-port` or `--load-extension`, switch AI control on with
`defaults write`, copy the profile to another folder and open it with
Sydora's key, read a chat's secret MCP address from `ps`. (Malware with
the user's password or accessibility rights is out of scope.) Controls:
SEC-CRED-1, SEC-CRED-2, SEC-CRED-3, SEC-CHR-1, SEC-AI-4, SEC-AI-5.

### T-AGENT — AI agents exceeding their scope

An agent (through Sydora's browser tools or the DevTools port) acting
without the user's permission, in other spaces or profiles, on sensitive
fields, or on browser-internal pages. Controls: SEC-AI-1, SEC-AI-2,
SEC-AI-5, SEC-AI-6.

### T-INJECT — prompt injection from web content

Text on a page (visible, hidden, in labels or titles) that tells the agent
to act. Marking cannot stop a model from obeying; the server-side limits
must hold whatever the model does. Controls: SEC-AI-1, SEC-AI-2, SEC-AI-3.

### T-SESSION — session theft

Cookies or tokens leaving the browser: decrypted through DevTools, read
from disk with a weak key, shared across profiles. Controls: SEC-PROF-1,
SEC-CRED-1, SEC-CRED-2, SEC-CRED-3.

### T-EXFIL — data leaving without consent

Page content sent to an AI provider beyond what the user asked, telemetry,
recordings, sync. Controls: SEC-AI-2, SEC-PRIV-1, SEC-TEL-1, SEC-REC-1,
SEC-SYNC-1.

### T-DIST — attacks on distribution and updates

A forged or replayed update manifest, a downgrade to a vulnerable build, a
frozen update channel, a development build installed as production, a
stolen release key. Controls: SEC-DIST-1.

### T-NET — network attackers

Interception or downgrade of connections. Controls: SEC-NET-1,
SEC-CRYPTO-1.
