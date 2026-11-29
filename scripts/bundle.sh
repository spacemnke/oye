#!/usr/bin/env bash
# Builds Oye and wraps it into build/Oye.app, build/Oye.zip and build/Oye.dmg.
# Usage: scripts/bundle.sh [debug|release]
#
# Signed with Developer ID and notarized by Apple when these are set (CI sets them from the
# repository's secrets; the same Apple ID, team and app-specific password as Talkie and DiscordDeck):
#   DEVELOPER_ID        "Developer ID Application: Name (TEAMID)", in the keychain
#   APPLE_ID, APPLE_TEAM_ID, APPLE_APP_PASSWORD   for notarytool
#   (or NOTARY_PROFILE, a notarytool keychain profile, on your own Mac)
# Without DEVELOPER_ID it's signed ad hoc, and macOS asks people to Open Anyway the first time.
#
# SPARKLE_PUBLIC_KEY, when set, goes into the app as the key its updates must be signed with.
# Without it the app doesn't update itself.
set -euo pipefail

CONFIG="${1:-release}"
cd "$(dirname "$0")/.."

swift build -c "$CONFIG" --arch arm64
swift build -c "$CONFIG" --arch x86_64
BIN="$(swift build -c "$CONFIG" --arch arm64 --show-bin-path)"
INTEL_BIN="$(swift build -c "$CONFIG" --arch x86_64 --show-bin-path)"

APP="build/Oye.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create "$BIN/Oye" "$INTEL_BIN/Oye" -output "$APP/Contents/MacOS/Oye"
lipo -info "$APP/Contents/MacOS/Oye"
cp Support/Info.plist "$APP/Contents/Info.plist"
BUILD="${OYE_BUILD:-1}"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" -c "Set :CFBundleShortVersionString 0.1.$BUILD" "$APP/Contents/Info.plist"
echo "Oye 0.1.$BUILD (build $BUILD)"
if [ -n "${SPARKLE_PUBLIC_KEY:-}" ]; then
  /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $SPARKLE_PUBLIC_KEY" "$APP/Contents/Info.plist"
  echo "Updates must be signed for $SPARKLE_PUBLIC_KEY"
else
  echo "No update key: this build won't update itself"
fi

# Fonts and demo faces ship inside the SwiftPM resource bundle.
if [ -d "$BIN/Oye_Oye.bundle" ]; then
  cp -R "$BIN/Oye_Oye.bundle" "$APP/Contents/Resources/"
fi

# Anything linked dynamically ships as frameworks next to the binary.
mkdir -p "$APP/Contents/Frameworks"
for framework in "$BIN"/*.framework; do
  if [ -d "$framework" ]; then cp -R "$framework" "$APP/Contents/Frameworks/"; fi
done
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/Oye"

ls "$APP/Contents/Frameworks"

if [ -n "${DEVELOPER_ID:-}" ]; then
  # Developer ID, inside out: Sparkle's helpers, then each framework, then the app. Hardened
  # runtime and a secure timestamp are what notarization asks for; every framework carries our
  # signature so the hardened runtime lets Oye load it.
  sign() { codesign --force --timestamp --options runtime --sign "$DEVELOPER_ID" "$@"; }
  SPARKLE="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
  if [ -e "$SPARKLE/XPCServices/Installer.xpc" ]; then sign "$SPARKLE/XPCServices/Installer.xpc"; fi
  if [ -e "$SPARKLE/XPCServices/Downloader.xpc" ]; then sign --preserve-metadata=entitlements "$SPARKLE/XPCServices/Downloader.xpc"; fi
  if [ -e "$SPARKLE/Autoupdate" ]; then sign "$SPARKLE/Autoupdate"; fi
  if [ -e "$SPARKLE/Updater.app" ]; then sign "$SPARKLE/Updater.app"; fi
  for framework in "$APP/Contents/Frameworks"/*.framework; do
    if [ -d "$framework" ]; then sign "$framework"; fi
  done
  # The fonts and faces bundle is data, signed as part of the app.
  sign --entitlements Support/Oye.entitlements "$APP"
  codesign --verify --deep --strict --verbose=2 "$APP"
else
  codesign --force --deep --sign - "$APP"
  # Naming the app by its bundle id keeps permissions from one ad hoc build to the next.
  codesign --force --sign - --requirements '=designated => identifier "com.spacemnke.oye"' "$APP"
fi
codesign --display --requirements - "$APP"

# Sends a file to Apple's notary service and waits; stops the build if Apple doesn't accept it.
NOTARIZE=""
if [ -n "${DEVELOPER_ID:-}" ] && { [ -n "${NOTARY_PROFILE:-}" ] || [ -n "${APPLE_ID:-}" ]; }; then NOTARIZE=1; fi
notarize() {
  local creds out id
  if [ -n "${NOTARY_PROFILE:-}" ]; then
    creds=(--keychain-profile "$NOTARY_PROFILE")
  else
    creds=(--apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_PASSWORD")
  fi
  echo "Notarizing $(basename "$1")..."
  out=$(xcrun notarytool submit "$1" "${creds[@]}" --wait 2>&1) || true
  echo "$out"
  id=$(echo "$out" | sed -n 's/^ *id: //p' | head -1)
  if ! echo "$out" | grep -q "status: Accepted"; then
    if [ -n "$id" ]; then xcrun notarytool log "$id" "${creds[@]}" || true; fi
    echo "Apple didn't accept $(basename "$1")" >&2
    exit 1
  fi
}

# The app must find its fonts and faces inside itself, not in the build folder.
test -f "$APP/Contents/Resources/Oye_Oye.bundle/Fonts/Inter-Regular.ttf" || { echo "Inter is missing from the app" >&2; exit 1; }

# Open it once, from somewhere else: if something is missing, it stops here instead of on your Mac.
CHECK="$(mktemp -d)"
cp -R "$APP" "$CHECK/Oye.app"
OYE_SMOKE_TEST=1 "$CHECK/Oye.app/Contents/MacOS/Oye" > "$CHECK/out.txt" 2>&1 &
SMOKE=$!
for _ in $(seq 1 30); do
  kill -0 "$SMOKE" 2>/dev/null || break
  sleep 1
done
if kill -0 "$SMOKE" 2>/dev/null; then
  kill "$SMOKE"
  echo "Oye didn't quit after its launch check" >&2
  exit 1
fi
wait "$SMOKE"
cat "$CHECK/out.txt"
grep -q "fonts found" "$CHECK/out.txt" || { echo "The packaged app couldn't find its fonts" >&2; exit 1; }

# Apple checks the app and issues a ticket, which is stapled on so it opens even offline.
if [ -n "$NOTARIZE" ]; then
  (cd build && ditto -c -k --keepParent Oye.app Oye-notarize.zip)
  notarize build/Oye-notarize.zip
  rm build/Oye-notarize.zip
  xcrun stapler staple "$APP"
  spctl --assess --type execute --verbose=4 "$APP"
fi
# The zip is what the updater downloads.
(cd build && ditto -c -k --keepParent Oye.app Oye.zip)

# A disk image with the app and a shortcut to Applications, ready to drag across. Installed this
# way the app belongs to you, so it can update itself without asking for a password.
STAGE="build/dmg"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Oye" -srcfolder "$STAGE" -ov -format UDZO "build/Oye.dmg"
rm -rf "$STAGE"
if [ -n "$NOTARIZE" ]; then
  codesign --force --timestamp --sign "$DEVELOPER_ID" build/Oye.dmg
  notarize build/Oye.dmg
  xcrun stapler staple build/Oye.dmg
  spctl --assess --type open --context context:primary-signature --verbose=4 build/Oye.dmg
  # Tells CI the downloads are notarized (the release notes say so).
  touch build/notarized
fi

# The older installer package, kept so earlier links still fetch a current build.
pkgbuild --component "$APP" --install-location /Applications --identifier com.spacemnke.oye \
  --version "0.1.$BUILD" "build/Oye-Installer.pkg"
ls -la build/Oye.zip build/Oye.dmg build/Oye-Installer.pkg
echo "Built $APP, build/Oye.zip and build/Oye.dmg${NOTARIZE:+ (signed and notarized)}"
