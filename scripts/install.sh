#!/bin/bash
# Builds MosaicoCam (Release), copies it to /Applications and opens it.
#
# Needs: XcodeGen (brew install xcodegen) and Config/Local.xcconfig with your team ID and
# bundle ID prefix (copy Config/Local.xcconfig.example).
#
# First build on a Mac: Xcode must be signed in to the Apple ID of the signing team
# (Xcode → Settings → Accounts). -allowProvisioningDeviceRegistration registers this Mac
# in that team so the development provisioning profile can include it.
set -euo pipefail
cd "$(dirname "$0")/.."

if ! command -v xcodegen >/dev/null; then
  echo "XcodeGen is required to generate MosaicoCam.xcodeproj: brew install xcodegen" >&2
  exit 1
fi
if ! grep -qE '^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*[A-Z0-9]{10}[[:space:]]*$' Config/Local.xcconfig 2>/dev/null; then
  echo "Set your Apple developer team first:" >&2
  echo "  cp Config/Local.xcconfig.example Config/Local.xcconfig" >&2
  echo "  then edit DEVELOPMENT_TEAM and MOSAICO_BUNDLE_ID_PREFIX in it (see README → Signing)." >&2
  exit 1
fi
xcodegen generate --quiet

# A new build number makes macOS replace the installed camera extension, which also drops
# the camera from apps that are open (they must be restarted). So only bump it when the
# extension's own sources change; app-only changes keep the previous number.
mkdir -p build
EXT_HASH="$(cat CameraExtension/* Shared/* | shasum -a 256 | cut -c1-16)"
STATE=build/extension-build.txt
if [ -f "$STATE" ] && [ "$(cut -d' ' -f1 "$STATE")" = "$EXT_HASH" ]; then
  BUILD_NUMBER="$(cut -d' ' -f2 "$STATE")"
  echo "Camera extension unchanged: keeping build $BUILD_NUMBER"
else
  BUILD_NUMBER="$(date +%Y%m%d%H%M)"
  echo "$EXT_HASH $BUILD_NUMBER" > "$STATE"
  echo "Camera extension changed: new build $BUILD_NUMBER (open camera apps will need a restart)"
fi
# The microphone driver's version: a hash of its sources (the app offers an update when it differs
# from the installed one).
DRIVER_VERSION="$(cat AudioDriver/*.c AudioDriver/Info.plist | shasum -a 256 | cut -c1-12)"
xcodebuild -project MosaicoCam.xcodeproj -scheme MosaicoCam -configuration Release \
  -derivedDataPath build/DerivedData \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" MOSAICO_DRIVER_VERSION="$DRIVER_VERSION" build | grep -E "error:|warning: .*signing|BUILD (SUCCEEDED|FAILED)"

APP=build/DerivedData/Build/Products/Release/MosaicoCam.app
codesign --verify --deep --strict "$APP"
osascript -e 'tell application "MosaicoCam" to quit' >/dev/null 2>&1 || true
sleep 1
pkill -x MosaicoCam 2>/dev/null || true   # a second copy (e.g. one left by a relaunch)
sleep 1
rm -rf /Applications/MosaicoCam.app
ditto "$APP" /Applications/MosaicoCam.app
echo "Installed /Applications/MosaicoCam.app (build $BUILD_NUMBER)"
open /Applications/MosaicoCam.app
