#!/usr/bin/env bash
# update-privacy-lists.sh <out dir>: makes the next privacy-lists release.
# Downloads EasyList and EasyPrivacy from easylist.to over HTTPS, checks
# them (size, header, how many rules adblock-rust parses), and writes into
# <out dir> the list files plus a new sydora/privacy-lists.json (next
# sequence, sizes, SHA-256) to commit. Publishing the release is the
# owner's step; the script prints the command and runs nothing remote.
#
# The lists are separate works (GPLv3 or CC BY-SA 3.0); they are mirrored
# unmodified, headers and attribution included.
set -euo pipefail
OUT="${1:?usage: update-privacy-lists.sh <out dir>}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
mkdir -p "$OUT"
# shellcheck source=/dev/null
source "$ROOT/sydora/identity.env"

python3 -I - "$ROOT/sydora/privacy-lists.json" "$OUT" "${REPOSITORY:-}" <<'PY'
import datetime, hashlib, json, os, subprocess, sys
lock, out, repo = sys.argv[1:4]
SOURCES = [("easylist", "https://easylist.to/easylist/easylist.txt"),
           ("easyprivacy", "https://easylist.to/easylist/easyprivacy.txt")]
MAX, MIN = 16 << 20, 100_000
old = {e["id"]: e for e in json.load(open(lock)).get("lists", [])}
entries = []
for list_id, url in SOURCES:
    path = os.path.join(out, f"{list_id}.txt")
    subprocess.run(["curl", "-fsSL", "--proto", "=https", "--max-filesize", str(MAX),
                    "-o", path, url], check=True)
    data = open(path, "rb").read()
    text = data.decode("utf-8")
    if not MIN <= len(data) <= MAX or not text.startswith("[Adblock Plus"):
        sys.exit(f"{url}: unexpected size ({len(data)}) or header; not using it")
    rules = sum(1 for line in text.splitlines() if line and not line.startswith(("!", "[")))
    if rules < 1_000:
        sys.exit(f"{url}: only {rules} rules; not using it")
    entries.append({"id": list_id, "file": f"{list_id}.txt",
                    "sequence": old.get(list_id, {}).get("sequence", 0) + 1,
                    "sha256": hashlib.sha256(data).hexdigest(), "bytes": len(data),
                    "source": url})
    print(f"{list_id}: {len(data)} bytes, {rules} rules", file=sys.stderr)
tag = "privacy-lists-" + datetime.datetime.now(datetime.UTC).strftime("%Y%m%d-%H%M")
spec = json.load(open(lock))
spec.update(tag=tag, lists=entries)
with open(os.path.join(out, "privacy-lists.json"), "w") as f:
    json.dump(spec, f, indent=2)
    f.write("\n")
files = " ".join(os.path.join(out, e["file"]) for e in entries)
print(f"""
Next, with the owner's yes (publishing a release):
  gh release create {tag} --repo {repo} --prerelease \\
    --title "Filter lists {tag[14:]}" --notes "EasyList and EasyPrivacy, unmodified (GPLv3 or CC BY-SA 3.0)." {files}
  cp {os.path.join(out, 'privacy-lists.json')} sydora/privacy-lists.json   # then commit it""")
PY
