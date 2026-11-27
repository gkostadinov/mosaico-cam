#!/bin/bash
# Builds the MosaicoCam Microphone audio driver (Release) and installs it into Core Audio.
#
# THIS SCRIPT ASKS FOR YOUR ADMINISTRATOR PASSWORD (sudo). It needs it to copy the driver to
# /Library/Audio/Plug-Ins/HAL/MosaicoCamMicrophone.driver and to restart Core Audio
# (coreaudiod). Restarting Core Audio stops all sound on this Mac for a moment; apps that were
# playing or recording may need to be restarted.
#
# Needs: XcodeGen (brew install xcodegen) and Config/Local.xcconfig with your team ID and bundle
# ID prefix (copy Config/Local.xcconfig.example).
# Remove the driver with scripts/uninstall_audio_driver.sh.
set -euo pipefail
cd "$(dirname "$0")/.."

DRIVER=MosaicoCamMicrophone.driver
HAL_DIR=/Library/Audio/Plug-Ins/HAL
BUILT=build/DerivedData/Build/Products/Release/$DRIVER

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

# Generate the Xcode project if it is missing, older than project.yml or lacks the driver scheme.
if [ ! -f MosaicoCam.xcodeproj/project.pbxproj ] || [ project.yml -nt MosaicoCam.xcodeproj/project.pbxproj ] \
  || [ ! -f MosaicoCam.xcodeproj/xcshareddata/xcschemes/MosaicoCamMicrophone.xcscheme ]; then
  xcodegen generate --quiet
fi

DRIVER_VERSION="$(cat AudioDriver/*.c AudioDriver/Info.plist | shasum -a 256 | cut -c1-12)"   # as scripts/install.sh
xcodebuild -project MosaicoCam.xcodeproj -scheme MosaicoCamMicrophone -configuration Release \
  -derivedDataPath build/DerivedData -allowProvisioningUpdates -quiet \
  MOSAICO_DRIVER_VERSION="$DRIVER_VERSION" build
codesign --verify --strict "$BUILT"
echo "Built $BUILT"

echo
echo "Installing needs administrator rights: sudo will now ask for your password."
echo "It copies $DRIVER to $HAL_DIR and restarts Core Audio (sound stops for a moment)."
sudo -v
sudo mkdir -p "$HAL_DIR"
sudo rm -rf "${HAL_DIR:?}/$DRIVER"
sudo ditto "$BUILT" "$HAL_DIR/$DRIVER"
sudo chown -R root:wheel "$HAL_DIR/$DRIVER"
# launchd starts coreaudiod again right away, and it loads the new driver.
sudo killall coreaudiod || true
echo "Installed $HAL_DIR/$DRIVER and restarted Core Audio."

# The microphone device is visible; the feed device is hidden, so it is not listed.
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if system_profiler SPAudioDataType 2>/dev/null | grep -q "MosaicoCam Microphone"; then
    echo "\"MosaicoCam Microphone\" is available as an input device."
    exit 0
  fi
  sleep 1
done
echo "Core Audio does not list \"MosaicoCam Microphone\" yet. To see why, run:" >&2
echo "  log show --last 2m --predicate 'process == \"coreaudiod\" OR process CONTAINS \"Core-Audio-Driver\"' | grep -i mosaico" >&2
exit 1
