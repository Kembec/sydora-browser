# Identity isolation, prompt egress and tab protection

What Sydora guarantees about profiles, about what leaves the Mac from the
command bar, and about tabs whose work Sydora cannot see. Security and
privacy controls are canonical in [`sydora/security/STANDARD.md`](../security/STANDARD.md);
search suggestions and credential-free fetches are in the privacy
constitution of the Workspace privacy work (`PRIVACY-CONSTITUTION.md`,
when merged). This page covers the command bar's local data, prompts and
manual protection, and does not restate those.

## Profiles: the boundary is the Chromium profile

A profile (a Chromium directory: `Default`, `Profile 2`, …) keeps its own
cookies, storage, logins and Chromium history. Cookies alone are not the
boundary: Sydora's own data must follow it too.

| Sydora data | Before | Now |
|---|---|---|
| Command bar history index (`History.sqlite`) | one table for every profile | one index per profile (`profile_visits`, key `(profile, url)`); every read names its scope |
| Address completion | any profile's pages | the current profile's pages only |
| Open tabs and pinned tabs in results | every space | spaces of the current profile |
| Closed tabs (archive) in results | every space | closed in a space of the current profile; entries with no known space are not shown |
| Search cache | keyed by query | none: the pages are in memory, apart by profile (`sydora/core`) |
| Private window | read every profile's history | records nothing, reads nothing, offers no chat |

**Across profiles** (Settings › Profile › Befehlsleiste › "In allen
Profilen suchen") is off by default and is the only cross-profile read. A
page found in another profile opens in a space of *that* profile, never
signed in as the current one; a page of a profile with no space is not
offered.

Agent chats (Claude Code sessions in the sidebar) are local tools, not
profile pages, and are still listed from every space.

### Migration of the old shared index

Version 0 of the index did not record which profile visited a page.
Nothing is reassigned by guess:

1. At the first launch with this version the table is renamed
   `legacy_visits` and is read by no one.
2. Before Chromium opens its profiles (`main.swift`), each legacy page goes
   to every profile whose **own Chromium history** (`<profile>/History`,
   opened read-only and immutable) contains it. With a single profile on
   disk every page is certainly its own (private windows never recorded).
3. Pages no profile's history contains stay in `legacy_visits`: never
   shown. The command bar offers, only while some exist, "Verlauf ohne
   Profil diesem Profil zuordnen" (adopt into the current profile) and
   "Verlauf ohne Profil löschen".
4. A profile whose history cannot be read is reported and tried again at
   the next launch; the migration is marked done (`user_version = 2`)
   only when every profile was read.

Rollback: an older build reads the table `visits`, which no longer exists,
and starts an empty index (it does not crash and loses nothing of
Chromium's own history; `legacy_visits` and `profile_visits` stay on disk
for a newer build).

## Prompts and the command bar (egress)

| Rule | How |
|---|---|
| Enter searches; a prompt is never routed by guessing | The "ask" row is always below the search row; the old "reads like a question → chat first" rule is removed. |
| A chat gets a question only by the user's pick | Asking is off until the user picks Claude or ChatGPT (Settings › Fragen in der Befehlsleiste). Libraries that already had a chat keep it; it is still only a row below. |
| Typing sends nothing to the chat's site | The ask row shows a symbol, not the site's icon, and builds the chat address only when run. |
| No automatic transfer between providers | The question goes to the chat the user picked, or to the search engine, never both. |
| Prompts are not kept by Sydora | `ServiceRegistry.persistableURL` strips the question of known prompt entries (`claude.ai/new?q=`, `chatgpt.com/?q=`/`prompt=`, `perplexity.ai/search?q=`) from the history index, saved tabs (`Library.json`), the archive, and a tab that sleeps (it wakes at the chat without re-sending the question; its page history is not kept). |
| Providers without a prompt address | Gemini and the rest: normal navigation; the user types into the site. No DOM injection, no guessed parameters. |
| Page content | Not read for any of this. |

Not covered here (dependencies):

- Remote search suggestions send typed text to the search engine while
  they are on; making them opt-in and filtering what may leave is the
  Workspace privacy work (`QueryEgress`, `sydora/security/egress.json`).
  Until it is merged, `main` still has suggestions on by default.
- Chromium's own history and session files (chrome://history, Current
  Session) still record a chat address with its question when the user
  runs the ask row; they belong to the profile and follow its deletion
  controls. Removing them would need an engine API that does not exist
  yet.

## Manual tab protection

Sydora frees memory by closing pages nobody looks at (sleeping tabs, and
the resource governor where it runs). It protects what it can observe:
visibility, sound, calls, loading, pages that would ask before leaving,
unsaved fields (governor). It cannot see a remote terminal's session, an
upload driven by script, a long generation in a hidden tab, or a sign-in
flow waiting on another device.

For those the user keeps the tab awake: command bar › "Tab wach halten"
(and "Tab darf wieder schlafen"). `keepsAwake(_:)`, which every sleep path
asks, honours it.

- At most 12 tabs at once; the 13th is refused with guidance.
- Not saved: it ends when the user releases it or quits.
- No domain is kept awake by default; AI and cloud sites are not exempt.

## Verification

| Check | Command |
|---|---|
| Registry, prompt stripping (unit) | `swift test --package-path sydora/integrations` |
| Migration, scopes, restarts, private windows, cache isolation, prompts in storage, command bar isolation, keystroke latency, manual protection | `sydora/dev/selftest.sh --profile-history-test` |
| Typed prompt egress (Chromium net log) and storage scan | `sydora/dev/egress-check.sh` |

Results are in [DEVELOPER-WORKLOAD.md](DEVELOPER-WORKLOAD.md).
