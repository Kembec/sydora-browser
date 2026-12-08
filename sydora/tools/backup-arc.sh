#!/bin/bash
# Hot, consistent backup of Arc's data. Read-only on the source.
set -euo pipefail
SRC="$HOME/Library/Application Support/Arc"
STAMP=$(date +%Y%m%d-%H%M%S)
ROOT="$HOME/Backups/Arc"           # outside iCloud Desktop/Documents; FileVault encrypts at rest
DST="$ROOT/arc-$STAMP"
umask 077
mkdir -p "$ROOT"; chmod 700 "$HOME/Backups" "$ROOT"
# 1) byte copy of everything (preserves xattrs/ACLs/perms)
ditto "$SRC" "$DST/Arc"
# 2) re-snapshot every SQLite DB with the online-backup API so live DBs are transactionally consistent
cd "$SRC"
find . -type f ! -name '*-journal' ! -name '*-wal' ! -name '*-shm' -size +0 -print0 | while IFS= read -r -d '' f; do
  if [ "$(head -c 15 "$f" 2>/dev/null)" = "SQLite format 3" ]; then
    out="$DST/Arc/$f"
    if sqlite3 "file:$f?mode=ro" ".timeout 5000" ".backup '$out.snap'" 2>/dev/null \
       && [ -s "$out.snap" ] && [ "$(sqlite3 "file:$out.snap?mode=ro" 'pragma integrity_check;' 2>/dev/null)" = ok ]; then
      mv -f "$out.snap" "$out"; rm -f "$out-journal" "$out-wal" "$out-shm"
      echo "$f" >> "$DST/sqlite-snapshotted.txt"
    else
      rm -f "$out.snap"; echo "$f" >> "$DST/sqlite-rawcopy-locked.txt"   # keep ditto's raw copy
    fi
  fi
done
# 3) keychain dependency note (metadata only, never the secret)
security find-generic-password -s "Arc Safe Storage" 2>/dev/null | grep -E '"(acct|svce)"' > "$DST/keychain-dependencies.txt" || true
# 3b) verify every SQLite file in the backup against its source
fail=0
while IFS= read -r f; do
  out="$DST/Arc/$f"; src="$SRC/$f"
  if [ -s "$src" ] && [ ! -s "$out" ]; then echo "FAIL empty: $f" >&2; fail=1; continue; fi
  r=$(cp "$out" "$DST/.chk.db" && sqlite3 "file:$DST/.chk.db?mode=ro" 'pragma quick_check(1);' 2>&1 || true); rm -f "$DST/.chk.db"
  echo "$r  $f" >> "$DST/sqlite-verification.txt"
done < <(cat "$DST/sqlite-snapshotted.txt" "$DST/sqlite-rawcopy-locked.txt" 2>/dev/null)
[ $fail = 0 ] || { echo "BACKUP INCOMPLETE" >&2; exit 1; }
# 4) manifest + checksums
cd "$DST"
find Arc -type f -print0 | sort -z | xargs -0 shasum -a 256 > SHA256SUMS
shasum -a 256 SHA256SUMS > SHA256SUMS.sha256
defaults read /Applications/Arc.app/Contents/Info.plist CFBundleShortVersionString > arc-version.txt
du -sh Arc > size.txt
echo "$DST"
