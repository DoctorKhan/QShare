#!/bin/bash
# Builds Ferry.app into ./build. Pass --install to also copy it to /Applications,
# --run to launch it afterwards.
set -euo pipefail
cd "$(dirname "$0")/.."

# Restarting the app drops any transfer in progress, so refuse while one is running.
if [[ " $* " == *" --install "* || " $* " == *" --run "* ]] && \
   lsof -nP -iTCP -sTCP:ESTABLISHED 2>/dev/null | grep -q "^Ferry"; then
  echo "Ferry is receiving a transfer right now; try again when it finishes." >&2
  exit 1
fi

xcodegen generate --quiet
xcodebuild -project Ferry.xcodeproj -scheme Ferry -configuration Release \
  -destination 'generic/platform=macOS' \
  -derivedDataPath build/DerivedData -quiet build

APP="build/Ferry.app"
rm -rf "$APP"
cp -R "build/DerivedData/Build/Products/Release/Ferry.app" "$APP"

# Release builds stamp the version from the tag, e.g. FERRY_VERSION=0.3.0.
if [ -n "${FERRY_VERSION:-}" ]; then
  plutil -replace CFBundleShortVersionString -string "$FERRY_VERSION" "$APP/Contents/Info.plist"
  plutil -replace CFBundleVersion -string "$(git rev-list --count HEAD)" "$APP/Contents/Info.plist"
fi

# Sign with a stable identity when one exists so macOS remembers the Local Network and
# Bluetooth permissions across rebuilds; otherwise fall back to an ad-hoc signature.
IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk 'NR==1 && /\)/ {print $2}')}"
# Nested code gets a plain signature; only the app itself carries the sandbox entitlements.
find "$APP/Contents" -depth \( -name "*.framework" -o -name "*.dylib" -o -name "*.xpc" \) \
  -exec codesign --force --sign "${IDENTITY:--}" {} \;
codesign --force --sign "${IDENTITY:--}" --entitlements App/Ferry.entitlements "$APP"
echo "Built $APP"

for arg in "$@"; do
  case "$arg" in
    --install)
      killall Ferry 2>/dev/null && sleep 1 || true
      rm -rf /Applications/Ferry.app
      cp -R "$APP" /Applications/Ferry.app
      APP="/Applications/Ferry.app"
      echo "Installed $APP"
      ;;
  esac
done
for arg in "$@"; do
  if [ "$arg" = "--run" ]; then
    killall Ferry 2>/dev/null && sleep 1 || true
    open "$APP"
  fi
done
