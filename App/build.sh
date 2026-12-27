#!/usr/bin/env bash
# Builds build/Sydora.app: the Swift app on Chrome's own framework with
# Sydora's layer (docs/chromium-engine.md).
#
# The engine is SYDORA_ENGINE_APP if set, else a local
# scripts/build-chromium.sh build (~/chromium/src/out/Sydora/Chromium.app),
# else the release CI built for this Chrome version and layer
# (scripts/fetch-chromium-engine.sh, into Vendor/engine).
set -euo pipefail

APP_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$APP_DIR/.." && pwd)"
CONFIG="${CONFIG:-debug}"
NAME="Sydora"
BUNDLE_ID="dev.sydora.kembec.community"
URL_SCHEME="sydora"
TYPE_PREFIX="dev.sydora.kembec.community"
BRAND_PLIST=""
# Sydora: the product identity (name, bundle id, scheme, repository,
# updater, signing) comes from sydora/brand.env; see sydora/README.md.
BRAND_ENV="${BRAND_ENV:-$ROOT/sydora/brand.env}"
if [[ -f "$BRAND_ENV" ]]; then source "$BRAND_ENV"; fi
APP="$APP_DIR/build/$NAME.app"
SWIFT_ARGS=(--package-path "$APP_DIR" -c "$CONFIG" ${SWIFT_EXTRA_ARGS[@]+"${SWIFT_EXTRA_ARGS[@]}"})
ENGINE_APP="${SYDORA_ENGINE_APP:-$HOME/chromium/src/out/Sydora/Chromium.app}"
if [[ -z "${SYDORA_ENGINE_APP:-}" && ! -d "$ENGINE_APP" ]]; then
  "$ROOT/scripts/fetch-chromium-engine.sh"
  ENGINE_APP="$ROOT/Vendor/engine/Chromium.app"
fi
export SYDORA_ENGINE_FRAMEWORKS="$ENGINE_APP/Contents/Frameworks"  # read by Package.swift
[[ -d "$SYDORA_ENGINE_FRAMEWORKS/Chromium Framework.framework" ]] ||
  { echo "No engine in $SYDORA_ENGINE_FRAMEWORKS" >&2; exit 1; }
VERSION="${SYDORA_VERSION:-0.1.0}"
# CI sets these; local builds are build 0 and never update themselves.
BUILD="${SYDORA_BUILD:-0}"
# The update channel the build starts on: "stable" for version tags.
CHANNEL="${SYDORA_CHANNEL:-nightly}"
COMMIT="${SYDORA_COMMIT:-$(git -C "$(dirname "$0")" rev-parse --short HEAD 2>/dev/null || echo dev)}"

# Sydora's Rust (sydora/docs/RUST.md): the core and the content blocker as one
# static library, always optimized, also in a debug build of the app.
export SYDORA_RUST_LIB="$APP_DIR/.build/rust/release"  # read by Package.swift
"$ROOT/sydora/scripts/build-rust.sh" "$APP_DIR/.build/rust"
# The blocker's filter lists, pinned in sydora/privacy-lists.json.
PRIVACY_LISTS="$("$ROOT/sydora/scripts/fetch-privacy-lists.sh")"

BIN="$(swift build "${SWIFT_ARGS[@]}" --show-bin-path)"
# SwiftPM does not notice a new static library: without its old binary, it links again.
if [[ "$SYDORA_RUST_LIB/libsydora_rust.a" -nt "$BIN/Sydora" ]]; then rm -f "$BIN/Sydora"; fi

swift build "${SWIFT_ARGS[@]}"

# write_plist <path> <executable> <bundle id> <display name> <extra plist entries>
# Written next to the target and moved into place, so that LaunchServices
# never reads a half-written Info.plist of a running Sydora (the Dock then
# shows a blank icon).
write_plist() {
  cat > "$1.new" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>$2</string>
  <key>CFBundleIdentifier</key><string>$3</string>
  <key>CFBundleName</key><string>$4</string>
  <key>CFBundleDisplayName</key><string>$4</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>de</string><string>fr</string><string>es</string><string>it</string></array>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
  $5
</dict>
</plist>
PLIST
  mv -f "$1.new" "$1"
}

# Replaces a file by rename, so a running Sydora keeps its old binary
# instead of being killed for a changed code signature.
install_file() {
  cp "$1" "$2.new" && mv -f "$2.new" "$2"
}

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
install_file "$BIN/Sydora" "$APP/Contents/MacOS/$NAME"
write_plist "$APP/Contents/Info.plist" "$NAME" "$BUNDLE_ID" "$NAME" "
  <key>NSPrincipalClass</key><string>OACApplication</string>
  <key>NSDockTilePlugIn</key><string>SydoraDockTile.docktileplugin</string>
  <key>SydoraCommit</key><string>$COMMIT</string>
  <key>SydoraChannel</key><string>$CHANNEL</string>
  $BRAND_PLIST
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleURLTypes</key>
  <array><dict>
    <key>CFBundleURLName</key><string>Web site URL</string>
    <key>CFBundleURLSchemes</key><array><string>http</string><string>https</string></array>
  </dict><dict>
    <key>CFBundleURLName</key><string>Sydora share link</string>
    <key>CFBundleURLSchemes</key><array><string>$URL_SCHEME</string></array>
  </dict></array>
  <key>CFBundleDocumentTypes</key>
  <array><dict>
    <key>CFBundleTypeName</key><string>HTML document</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSItemContentTypes</key><array><string>public.html</string><string>public.xhtml</string></array>
    <key>LSHandlerRank</key><string>Default</string>
  </dict></array>
  <key>UTExportedTypeDeclarations</key>
  <array><dict>
    <key>UTTypeIdentifier</key><string>$TYPE_PREFIX.tab</string>
    <key>UTTypeDescription</key><string>$NAME tab</string>
    <key>UTTypeConformsTo</key><array><string>public.data</string></array>
  </dict><dict>
    <key>UTTypeIdentifier</key><string>$TYPE_PREFIX.space</string>
    <key>UTTypeDescription</key><string>$NAME space</string>
    <key>UTTypeConformsTo</key><array><string>public.data</string></array>
  </dict></array>
  <key>NSCameraUsageDescription</key><string>Websites can ask to use your camera.</string>
  <key>NSMicrophoneUsageDescription</key><string>Websites can ask to use your microphone. Sydora also records audio when you ask it to, with the microphone button in the sidebar or ⌥⌘A.</string>
  <key>NSBluetoothAlwaysUsageDescription</key><string>Websites can ask to use your Bluetooth devices.</string>
  <key>NSLocationUsageDescription</key><string>Websites can ask for your location.</string>
  <key>NSAppleEventsUsageDescription</key><string>The player in the sidebar can pause Spotify and skip its songs.</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>Sydora shows your next meeting in the sidebar, with a button to join the call.</string>
  <key>NSCalendarsUsageDescription</key><string>Sydora shows your next meeting in the sidebar, with a button to join the call.</string>"
# Chrome's framework, with its helper apps inside (Versions/<v>/Helpers).
rsync -a --delete "$SYDORA_ENGINE_FRAMEWORKS/Chromium Framework.framework" "$APP/Contents/Frameworks/"
FRAMEWORK="$APP/Contents/Frameworks/Chromium Framework.framework"
rsync -a --delete "$APP_DIR/Resources/" "$APP/Contents/Resources/"
# The filter lists the content blocker starts with (none until lists are
# pinned: PrivacyShield then says so instead of pretending to block).
if [[ -n "$PRIVACY_LISTS" ]]; then
  rsync -a --delete "$PRIVACY_LISTS/" "$APP/Contents/Resources/PrivacyLists/"
fi
# Chrome takes its language from the app's localizations (macOS's preferred
# one among them): the same, empty ones Chromium.app has, beside Sydora's.
for lproj in "$ENGINE_APP"/Contents/Resources/*.lproj; do
  mkdir -p "$APP/Contents/Resources/$(basename "$lproj")"
done

# The Dock's plug-in, which shows the chosen app icon while Sydora is
# closed (Sources/SydoraDockTile).
PLUGIN="$APP/Contents/PlugIns/SydoraDockTile.docktileplugin"
mkdir -p "$PLUGIN/Contents/MacOS"
clang -bundle -fobjc-arc -O2 -arch arm64 ${DOCKTILE_CLASS:+-DSydoraDockTile=$DOCKTILE_CLASS} -mmacosx-version-min=15.0 -framework AppKit \
  -o "$PLUGIN/Contents/MacOS/SydoraDockTile" "$APP_DIR/Sources/SydoraDockTile/SydoraDockTile.m"
write_plist "$PLUGIN/Contents/Info.plist" "SydoraDockTile" "$BUNDLE_ID.docktile" "SydoraDockTile" \
  "<key>NSPrincipalClass</key><string>${DOCKTILE_CLASS:-SydoraDockTile}</string>
  <key>SydoraSupportFolder</key><string>$NAME</string>
  <key>SydoraDockNotification</key><string>$TYPE_PREFIX.dockIconChanged</string>"
sed -i '' 's|<key>CFBundlePackageType</key><string>APPL</string>|<key>CFBundlePackageType</key><string>BNDL</string>|' "$PLUGIN/Contents/Info.plist"

# The helper that plays Spotify's FairPlay tracks for Chromium pages
# (Sources/SydoraFairPlay, FairPlay.swift): an app of its own, without a
# Dock icon, so macOS shows it under Now Playing with Sydora's name.
FAIRPLAY="$APP/Contents/Helpers/SydoraFairPlay.app"
mkdir -p "$FAIRPLAY/Contents/MacOS" "$FAIRPLAY/Contents/Resources"
install_file "$BIN/SydoraFairPlay" "$FAIRPLAY/Contents/MacOS/SydoraFairPlay"
install_file "$APP_DIR/Resources/AppIcon.icns" "$FAIRPLAY/Contents/Resources/AppIcon.icns"
write_plist "$FAIRPLAY/Contents/Info.plist" "SydoraFairPlay" "$BUNDLE_ID.fairplay" "$NAME" "
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSUIElement</key><true/>"

# Signatures, inside out. SIGN_IDENTITY (a Developer ID, set by CI) signs
# with the hardened runtime for notarization; without it, ad hoc.
SIGNING="$APP_DIR/Signing"
if [[ -n "${SIGN_IDENTITY:-}" ]]; then
  sign() { codesign --force --timestamp --options runtime --sign "$SIGN_IDENTITY" "$@"; }
else
  sign() { codesign --force --sign - "$@"; }
fi
# Chrome's helper apps and tools inside the framework, before the
# framework; the helpers with Chrome's entitlements (JIT for V8 and
# SwiftShader). Chrome looks them up by name per process type.
for item in "$FRAMEWORK"/Versions/Current/Helpers/*; do
  case "$item" in
    *"Plugin).app") sign --entitlements "$SIGNING/HelperPlugin.entitlements" "$item" ;;
    *"Alerts).app") sign "$item" ;;
    # The plain helper runs the utility processes, Widevine's among them.
    *"/Chromium Helper.app" | *"(Aperitif).app") sign --entitlements "$SIGNING/HelperUtility.entitlements" "$item" ;;
    *.app) sign --entitlements "$SIGNING/Helper.entitlements" "$item" ;;
    *) sign "$item" ;;
  esac
done
for library in "$FRAMEWORK"/Libraries/*.dylib; do
  if [[ -f "$library" ]]; then sign "$library"; fi
done
sign "$FRAMEWORK"
sign "$PLUGIN"
sign --entitlements "$SIGNING/FairPlay.entitlements" "$FAIRPLAY"
sign --entitlements "$SIGNING/Sydora.entitlements" "$APP"

# Let LaunchServices (and the Dock) pick up the rebuilt bundle and its icon.
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
[ -x "$LSREGISTER" ] && "$LSREGISTER" -f "$APP"

echo "Built $APP"
