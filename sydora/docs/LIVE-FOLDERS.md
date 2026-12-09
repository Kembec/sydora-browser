# Live Folders

Pinned folders that fill themselves with open pull requests or issues from
a GitHub search, like Arc's. The first integration built under the
[performance constitution](PERFORMANCE-CONSTITUTION.md); its contract is the
`live-folders` entry of [`sydora/perf/budgets.json`](../perf/budgets.json).

## Pieces

| Piece | Where | Does |
|---|---|---|
| Lifecycle, gate, coordinator, cache, service | `sydora/integrations` (`SydoraIntegrations`, Foundation only) | When to work, how many requests at once, sharing, backoff, bounds. Unit-tested. |
| `LiveFolders` | `App/Sources/OpenArch/Model/LiveFolders.swift` | Feeds the lifecycle with the app's signals, owns the timer and the per-folder tasks, applies answers to the folders. |
| `WebSessionProvider` | same file | One request per call to github.com with the space's profile. |
| Hooks | `AppDelegate` (shown spaces, memory pressure), `BrowserWindowController.switchSpace` | `// Sydora:` lines. |

## Behaviour

- **No live folder: dormant.** No timer, no task, no cache. The first
  folder created refreshes at once (a click is explicit work, `busy`).
- **Only spaces shown in a window refresh on a timer**: every 5 min while
  the app is in front (`active`), every 15 min when it is not
  (`background`). One timer for all folders, at the next due folder, with
  10 % tolerance so macOS can coalesce the wakeup.
- **Hidden spaces never refresh on a timer.** When a space is shown, its
  folders older than 5 min refresh then (event-driven); until the answer
  arrives they show what they had.
- **Pressure.** Memory warning, serious heat or Low Power Mode: no
  background refresh, and the active interval doubles, until 120 s after
  they end. Critical pressure or heat: only clicks and spaces being shown.
- **Sharing.** Folders with the same search in spaces of the same profile
  share one request; each pull request's newest commit and checks are asked
  once for all the folders that show it. Checks of a commit already seen as
  passed or failed are kept 30 min; pending ones 1 min.
- **Limits.** 4 requests at once while active, 2 in the background; user
  clicks go first.
- **Cancellation.** A newer refresh of a folder cancels the older; an answer
  for a folder whose search changed, or that was deleted, is dropped; a
  request nobody waits for any more is not sent.
- **Failures.** No connection or 5xx: the profile backs off 30 s, doubling to
  30 min, ±20 % jitter; clicks may retry. 429/403 (rate limit): 5 min
  doubling to 1 h, clicks included. A folder whose own request failed keeps
  its tabs and shows "failed" (as before); one skipped because its profile
  is backing off keeps its tabs without a new warning.
- **Incremental.** An unchanged answer touches nothing: no redraw, no
  `Library.json` save. Changed titles, tabs and checks are written alone.
- **Isolation.** Every request, cache entry and backoff carries the profile;
  two profiles never share an answer, even for the same search.
- **No renderer.** Requests go through Chromium's network stack
  (`OACProfile.fetchURL`, a `SimpleURLLoader` in the browser process); no
  page, WebView or renderer is created.

## Provider boundary and the official API

`LiveFolderProvider` (search, newest commit, checks) is the only thing that
knows where data comes from. Today it is `WebSessionProvider`: github.com's
own JSON endpoints with the space's cookies — **internal endpoints of
GitHub's web app, which can change without notice** — and two requests per
pull request for its checks.

`GitHubGraphQL` (in `sydora/integrations`) is the official replacement: one
GraphQL search returns the results **and** each pull request's
`statusCheckRollup`, so a folder costs one request instead of 1 + 2 × pull
requests, and rate limits are documented. The query and the parser are
written and tested; **the provider is not wired**, because the official API
needs a token and Sydora has no legitimate way to get one yet:

- Sydora does not read cookies, tokens or credentials of a profile, of the
  keychain or of another tool (`gh`, git credential helpers) to call it.
- Legitimate options, each needing a decision outside this code: an OAuth
  app registered for Sydora (device flow, `repo`/`read:org` scopes, a client
  id in `identity.env`), or a fine-grained token the user pastes on purpose
  into Settings, stored in the keychain item of the build.

Until then RF-002 is **partial**: the efficiency work (sharing, limits,
backoff, lifecycle) is done for the web provider; the migration to official
APIs is prepared, not done.

Not available with the web provider: conditional requests (`ETag`,
`If-None-Match`) and `Retry-After`/`X-RateLimit-*` headers — the engine's
`fetchURL` returns only the body and the status. Reading response headers
needs a change in `engine/chromium/openarch/profile.mm` and an engine
rebuild (Chromium update protocol, ENGINE.md); with the official API the
GraphQL rate-limit fields would carry the same information in the body.

## Verify

```sh
swift test --package-path sydora/integrations                 # 35 unit tests
sydora/dev/selftest.sh --livefolders-test                     # in the app, fake GitHub
sydora/dev/livefolders-memory.sh 5                            # incremental memory
swift run -c release --package-path sydora/integrations LiveFoldersBench   # before/after model
```
