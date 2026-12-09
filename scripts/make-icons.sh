#!/usr/bin/env bash
# Builds Sydora's app icons from the Kinetic brand sources in sydora/brand
# (vector masters and their PNG renders, see sydora/brand/README.md):
#
#   App/Resources/AppIcon.icns              the app's own icon, Kinetic, 16–1024 px
#   App/Resources/AppIcons/<theme>.icns     the other Dock themes, 16–512 px
#   App/Resources/AppIcons/kinetic-mark.png the mark alone on the Kinetic tile's
#                                           grid, for the "Space color" icon
#   website/assets/icon.png, docs-site/…    512 px, for the web
#
# Run it after changing anything in sydora/brand/icons, then rebuild the app.
# Needs only macOS's iconutil (which checks every .icns); rsvg-convert
# (Homebrew librsvg), when installed, renders the mark layer from
# icons/svg/kinetic.svg.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BRAND="$ROOT/sydora/brand/icons"
RESOURCES="$ROOT/App/Resources"
THEMES=(ivory aqua citron outline prism)   # Kinetic is AppIcon.icns itself
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

# The PNG renders go into the .icns as they are (iconutil would re-encode
# them, at twice the size): "icns", the file's length, then per size a
# four-letter type, the entry's length and the PNG. Only 16 and 32 px at
# 1x come from iconutil (ic04/ic05, ARGB): Finder shows PNGs in those
# entries (icp4/icp5) as noise.
be32() {
  local octal
  octal="$(printf '\\%03o\\%03o\\%03o\\%03o' $(( $1 >> 24 & 255 )) $(( $1 >> 16 & 255 )) $(( $1 >> 8 & 255 )) $(( $1 & 255 )))"
  printf '%b' "$octal"
}

# icns <theme> <with 1024 px: yes|no> <output .icns>
icns() {
  local png="$BRAND/png/$1" body="$OUT/$1.body" small="$OUT/$1.small" type size entries
  mkdir -p "$small.iconset"
  cp "$png/16.png" "$small.iconset/icon_16x16.png"
  cp "$png/32.png" "$small.iconset/icon_32x32.png"
  iconutil -c icns "$small.iconset" -o "$small.icns"
  entries=(ic07:128 ic08:256 ic09:512)
  # The Dock never draws a theme larger than 512 px; Finder shows only the
  # app's own icon, which keeps the 1024 px version (ic10, 512 pt at 2x).
  if [[ "$2" == yes ]]; then entries+=(ic10:1024); fi
  entries+=(ic11:32 ic12:64 ic13:256 ic14:512)   # 16, 32, 128, 256 pt at 2x
  {
    tail -c +9 "$small.icns"   # its entries, without the "icns" header
    for entry in "${entries[@]}"; do
      type="${entry%%:*}"; size="${entry##*:}"
      printf '%s' "$type"
      be32 $(( $(stat -f %z "$png/$size.png") + 8 ))
      cat "$png/$size.png"
    done
  } > "$body"
  { printf icns; be32 $(( $(stat -f %z "$body") + 8 )); cat "$body"; } > "$3.new"
  # macOS must read it back: every size, as an iconset.
  iconutil -c iconset "$3.new" -o "$OUT/$1.check.iconset"
  mv -f "$3.new" "$3"
}

icns kinetic yes "$RESOURCES/AppIcon.icns"
mkdir -p "$RESOURCES/AppIcons"
for theme in "${THEMES[@]}"; do
  icns "$theme" no "$RESOURCES/AppIcons/$theme.icns"
done

# The mark layer: kinetic.svg without its tile (the two <rect>s), at 512 px.
if command -v rsvg-convert >/dev/null; then
  sed -E 's#<rect [^>]*/>##g' "$BRAND/svg/kinetic.svg" > "$OUT/mark.svg"
  rsvg-convert -w 512 -h 512 "$OUT/mark.svg" -o "$RESOURCES/AppIcons/kinetic-mark.png"
else
  echo "rsvg-convert not installed: kept App/Resources/AppIcons/kinetic-mark.png as it is" >&2
fi

cp "$BRAND/png/kinetic/512.png" "$ROOT/website/assets/icon.png"
cp "$BRAND/png/kinetic/512.png" "$ROOT/docs-site/src/assets/icon.png"
cp "$BRAND/png/kinetic/512.png" "$ROOT/docs-site/public/favicon.png"
echo "Wrote App/Resources/AppIcon.icns, App/Resources/AppIcons and the web icons; rebuild the app to use them."
