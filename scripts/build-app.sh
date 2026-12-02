#!/usr/bin/env bash
# Builds Tuck.app into ./build. Signs with your first "Apple Development" identity
# (so macOS keeps Accessibility / Screen Recording grants across rebuilds),
# or ad-hoc if none is found. Override with SIGN_IDENTITY="..." ./scripts/build-app.sh
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
BIN="$(swift build -c release --show-bin-path)/Tuck"
HELPER="$(swift build -c release --show-bin-path)/TuckFanHelper"

APP="build/Tuck.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Tuck"
# The fan helper (root daemon). SMJobBless installs it from here, named after its label, only when
# the user enables fan control.
mkdir -p "$APP/Contents/Library/LaunchServices"
cp "$HELPER" "$APP/Contents/Library/LaunchServices/com.talialabs.tuck.FanHelper"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/ThirdPartyNotices.txt "$APP/Contents/Resources/"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

IDENTITY="${SIGN_IDENTITY:-$(security find-identity -p codesigning -v 2>/dev/null | awk -F'"' '/Apple Development/{print $2; exit}')}"
if [ -n "${IDENTITY}" ]; then
  # Inside first: the helper gets its own identifier (launchd and the client check rely on it).
  codesign --force --options runtime --identifier com.talialabs.tuck.FanHelper --sign "$IDENTITY" "$APP/Contents/Library/LaunchServices/com.talialabs.tuck.FanHelper"
  codesign --force --options runtime --sign "$IDENTITY" "$APP"
  echo "Signed with: $IDENTITY"
else
  codesign --force --identifier com.talialabs.tuck.FanHelper --sign - "$APP/Contents/Library/LaunchServices/com.talialabs.tuck.FanHelper"
  codesign --force --sign - "$APP"
  echo "Ad-hoc signed (permissions may need re-granting after each rebuild)"
fi
echo "Built $APP"

# --install: copy to /Applications (where Screen Time, Spotlight and Launch at Login expect it)
# and relaunch from there.
if [ "${1:-}" = "--install" ]; then
  pkill -x Tuck || true
  sleep 0.5
  /bin/rm -rf /Applications/Tuck.app
  ditto "$APP" /Applications/Tuck.app
  open /Applications/Tuck.app
  echo "Installed /Applications/Tuck.app"
fi
