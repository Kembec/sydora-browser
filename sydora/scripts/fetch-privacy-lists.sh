#!/usr/bin/env bash
# Puts the filter lists pinned in sydora/privacy-lists.json into
# Vendor/privacy-lists/<tag>/ with the manifest the app reads (lists.json),
# each list verified by size and SHA-256, and prints that folder. Downloads
# only from this repository's privacy-lists-* release (REPOSITORY in
# sydora/identity.env, or SYDORA_LISTS_MIRROR). Never trusts a hash fetched
# from the network. Prints nothing when no lists are pinned yet.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LOCK="${SYDORA_PRIVACY_LISTS_LOCK:-$ROOT/sydora/privacy-lists.json}"
# shellcheck source=/dev/null
source "$ROOT/sydora/identity.env"
MIRROR="${SYDORA_LISTS_MIRROR:-${REPOSITORY:-}}"

python3 -I - "$LOCK" "${SYDORA_PRIVACY_LISTS_VENDOR:-$ROOT/Vendor/privacy-lists}" "$MIRROR" <<'PY'
import hashlib, json, os, re, subprocess, sys
lock, vendor, mirror = sys.argv[1:4]
spec = json.load(open(lock))
tag, lists = spec.get("tag", ""), spec.get("lists", [])
if not tag:
    if lists:
        sys.exit(f"{lock}: lists without a tag")
    print("fetch-privacy-lists: no filter lists pinned yet (sydora/privacy-lists.json)", file=sys.stderr)
    sys.exit(0)
if not re.fullmatch(r"privacy-lists-[0-9A-Za-z.-]+", tag) or not lists:
    sys.exit(f"{lock}: bad tag or no lists")
if not mirror:
    sys.exit("fetch-privacy-lists: no REPOSITORY in sydora/identity.env")
target = os.path.join(vendor, tag)
os.makedirs(target, exist_ok=True)
MAX = 16 << 20
def ok(path, entry):
    if not os.path.isfile(path) or os.path.getsize(path) != entry["bytes"]:
        return False
    return hashlib.sha256(open(path, "rb").read()).hexdigest() == entry["sha256"].lower()
for entry in lists:
    name = entry["file"]
    if not re.fullmatch(r"[a-z0-9][a-z0-9._-]*\.txt", name) or not 0 < entry["bytes"] <= MAX \
            or not re.fullmatch(r"[0-9a-fA-F]{64}", entry["sha256"]):
        sys.exit(f"{lock}: bad entry for {name!r}")
    path = os.path.join(target, name)
    if ok(path, entry):
        continue
    url = f"https://github.com/{mirror}/releases/download/{tag}/{name}"
    subprocess.run(["curl", "-fsSL", "--proto", "=https", "--max-filesize", str(MAX),
                    "-o", path + ".part", url], check=True)
    os.replace(path + ".part", path)
    if not ok(path, entry):
        os.remove(path)
        sys.exit(f"fetch-privacy-lists: SIZE OR SHA-256 MISMATCH for {name} from {mirror}: refusing it")
manifest = {"lists": [{k: e[k] for k in ("id", "file", "sequence", "sha256", "bytes")} for e in lists]}
with open(os.path.join(target, "lists.json"), "w") as f:
    json.dump(manifest, f, indent=1)
print(f"fetch-privacy-lists: {tag} ({len(lists)} lists) from {mirror}, sha256 verified", file=sys.stderr)
print(target)
PY
