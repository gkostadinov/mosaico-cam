#!/bin/bash
# Builds a release of MosaicoCam signed with Developer ID and notarized by Apple, as a zip in
# build/release/. Notarization goes through the Apple account signed in to Xcode
# (Xcode → Settings → Accounts), which must belong to the team in Config/Local.xcconfig and have
# a "Developer ID Application" certificate.
#
#   scripts/release.sh          # archive, export + upload for notarization, wait, zip
#
# First: scripts/build_deepfilternet.sh (the release ships DeepFilterNet 3 when it is built). The
# super-resolution models are left out: their training data is for research only (see
# THIRD_PARTY_NOTICES.md); people convert them on their own Mac with scripts/convert_models.sh.
set -euo pipefail
cd "$(dirname "$0")/.."

TEAM="$(grep -E '^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=' Config/Local.xcconfig | sed -E 's/.*=[[:space:]]*//; s/[[:space:]]*$//')"
[ -n "$TEAM" ] || { echo "Set DEVELOPMENT_TEAM in Config/Local.xcconfig" >&2; exit 1; }
xcodegen generate --quiet

VERSION="$(grep -E '^[[:space:]]*MARKETING_VERSION:' project.yml | head -1 | sed -E 's/.*"([^"]+)".*/\1/')"
# Same build-number rule as scripts/install.sh: it changes only when the camera extension does.
EXT_HASH="$(cat CameraExtension/* Shared/* | shasum -a 256 | cut -c1-16)"
STATE=build/extension-build.txt
mkdir -p build
if [ -f "$STATE" ] && [ "$(cut -d' ' -f1 "$STATE")" = "$EXT_HASH" ]; then
  BUILD_NUMBER="$(cut -d' ' -f2 "$STATE")"
else
  BUILD_NUMBER="$(date +%Y%m%d%H%M)"
  echo "$EXT_HASH $BUILD_NUMBER" > "$STATE"
fi
DRIVER_VERSION="$(cat AudioDriver/*.c AudioDriver/Info.plist | shasum -a 256 | cut -c1-12)"

ARCHIVE=build/release/MosaicoCam.xcarchive
OUT=build/release
rm -rf "$OUT"
mkdir -p "$OUT"
echo "Archiving MosaicoCam $VERSION (build $BUILD_NUMBER)…"
xcodebuild -project MosaicoCam.xcodeproj -scheme MosaicoCam -configuration Release \
  -archivePath "$ARCHIVE" -allowProvisioningUpdates \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" MOSAICO_DRIVER_VERSION="$DRIVER_VERSION" MOSAICO_BUNDLE_MODELS=NO archive \
  | grep -E "error:|warning: .*signing|ARCHIVE (SUCCEEDED|FAILED)"

cat > "$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>developer-id</string>
  <key>destination</key><string>upload</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>$TEAM</string>
</dict>
</plist>
PLIST

echo "Signing with Developer ID and sending to Apple's notary service…"
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist "$OUT/ExportOptions.plist" \
  -exportPath "$OUT/upload" -allowProvisioningUpdates | grep -E "error:|EXPORT (SUCCEEDED|FAILED)|Upload"

echo "Waiting for notarization (usually a few minutes)…"
for _ in $(seq 1 60); do
  if xcodebuild -exportNotarizedApp -archivePath "$ARCHIVE" -exportPath "$OUT/app" >/dev/null 2>&1; then
    break
  fi
  sleep 30
done
APP="$OUT/app/MosaicoCam.app"
[ -d "$APP" ] || { echo "Notarization didn't finish in 30 minutes; run again later:" >&2
  echo "  xcodebuild -exportNotarizedApp -archivePath $ARCHIVE -exportPath $OUT/app" >&2; exit 1; }

xcrun stapler validate "$APP"
spctl --assess --type execute --verbose=2 "$APP"
ZIP="$OUT/MosaicoCam-$VERSION.zip"
ditto -c -k --keepParent "$APP" "$ZIP"
shasum -a 256 "$ZIP" | tee "$ZIP.sha256"
echo "Release: $ZIP"
