# Migrating from Arc to Sydora

Arc stays installed and untouched: Sydora reads Arc's folder (from copies)
and writes only to its own. You can keep using Arc afterwards; a re-import
later replaces Sydora's imported profiles again (the previous Sydora folder is
moved aside as "… (vor Arc-Import …)", never deleted).

## What comes over

| Arc | Sydora | Notes |
|---|---|---|
| Spaces, their order, names, icons, colours/themes | Spaces | same order; the space Arc had selected stays selected |
| Space ↔ profile | Space → profile | each Arc profile becomes a Sydora profile with its Arc name; spaces keep their profile |
| Pinned tabs, folders, split views | Pinned section | same tree (folders start collapsed) |
| Unpinned ("Today") tabs | Today section | |
| Favorites (top apps) per profile | Favorites per profile | profiles from another Mac (foreign machine id, no space here) are skipped |
| Cookies (signed-in sessions) | each profile's own Chromium folder | decrypted with "Arc Safe Storage", re-encrypted with "Sydora Safe Storage" |
| Passwords (`Login Data`) | same, re-encrypted | |
| History, autofill, Local Storage, IndexedDB, Service Workers, extensions and their settings | each profile's folder | copied as Chromium data |
| Archived tabs | Archive | newest 500; merged without duplicates on re-import |
| Link routing default ("open links in Little Arc") | Settings | the "URL contains" rules are not mapped |
| Sidebar width | Settings | clamped to 200–440 |

Not recoverable, with reasons: see the report's last section and
`KNOWN-ISSUES.md` (Easels and Notes live on Arc's servers; passkeys and the
trusted vault are device/account bound; Arc's account/sync).

## Steps

1. **Quit Arc** (⌘Q, and check it is not in the Dock as running). Arc's
   databases are locked while it runs; a cold backup is complete.
2. **Cold backup**:

       sydora/tools/backup-arc.sh

   Must end with all checksums OK and every database `ok` in
   `sqlite-verification.txt`. Keep it until you are sure.
3. **Marker** to prove Arc's folder is not written to:

       touch ~/Backups/Arc/.import-marker

4. **Install**:

       sydora/scripts/update.sh install-local App/build/Sydora.app

   It starts Sydora for a 25-second health check. Quit it (⌘Q) afterwards.
5. **Import**: open Sydora → the onboarding offers the Arc import (later:
   the File menu or the sidebar's "Import from Arc …" — German source string
   "Aus Arc importieren …", shown translated) → **"Take everything"**
   ("Alles übernehmen"), not "Sidebar only". Sydora restarts once to load
   the imported profiles.

   **Keychain:** macOS will show
   *"Sydora wants to use your confidential information stored in "Arc Safe
   Storage" in your keychain."* Type your **Mac login password** and click
   **Allow** (once) or **Always Allow** (re-imports won't ask again). This
   lets Sydora read the key Arc uses to encrypt cookies; without it the
   structure imports but cookies stay unreadable (sites ask you to sign in
   again). Sydora also creates its own item "Sydora Safe Storage"; macOS
   does not ask for that. Nothing else in the keychain is read.
6. **Reconcile**:

       python3 -I sydora/tools/arc_reconcile.py --arc ~/Backups/Arc/<newest>/Arc

   Writes `~/Backups/Arc/reconciliation-<time>.md` (mode 600, local only).
   Expected: 0 structural differences, 0 in the isolation column.
7. **Arc untouched** (Arc still quit):

       find ~/Library/Application\ Support/Arc -newer ~/Backups/Arc/.import-marker | wc -l   # expect 0
       codesign --verify /Applications/Arc.app && spctl -a -vv /Applications/Arc.app   # "accepted", Notarized Developer ID

## Verify sessions

Cookie counts do not prove you are signed in. With Sydora running:

1. In a space of each profile, open 5–10 sites where you were signed in in
   that Arc profile (mail, GitHub, Google, Slack, your work tools). Note
   which show you signed in. Sites protected with device-bound session
   credentials (DBSC) or passkeys may ask again — that is expected and must
   not be forced.
2. **Two accounts at once**: open the same service (e.g. Gmail) in a space
   of one profile (say *Personal*) and in a space of another (*Work*): each shows its
   own account, at the same time.
3. **No contamination**: signing out in one profile must not sign out the
   other; the report's isolation table stays at 0.
4. **Persistence**: quit Sydora (⌘Q), reopen: same spaces, tabs, sessions.
   Restart the Mac, reopen: the same. Run the reconciliation again: same
   counts (more history/cookies is fine).

## Undo

- Sydora only: quit it, `sydora/scripts/update.sh rollback --with-data`, or
  delete `/Applications/Sydora.app` and `~/Library/Application Support/Sydora`
  (and the keychain item "Sydora Safe Storage"). Arc is not affected.
- Arc: unchanged; the cold backup restores it byte for byte if ever needed
  (`ditto <backup>/Arc ~/Library/Application\ Support/Arc` with Arc quit,
  after checking `shasum -c SHA256SUMS` in the backup).
