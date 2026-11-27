#!/bin/bash
# Builds and runs the host smoke test for the MosaicoCam Microphone audio driver.
#
# The test loads the driver bundle into its own process only: nothing is installed, Core Audio
# (coreaudiod) is not touched and no admin password is needed.
#
# Usage:
#   AudioDriver/Tests/run_smoke.sh [path/to/MosaicoCamMicrophone.driver]
#       Tests that bundle, by default the Release build in build/DerivedData. Build it with:
#       xcodebuild -project MosaicoCam.xcodeproj -scheme MosaicoCamMicrophone -configuration Release \
#         -derivedDataPath build/DerivedData build
#   AudioDriver/Tests/run_smoke.sh --asan
#       Builds a copy of the driver from source with AddressSanitizer and UndefinedBehaviorSanitizer
#       and tests that one.
#   AudioDriver/Tests/run_smoke.sh --tsan
#       The same with ThreadSanitizer.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SRC="$ROOT/AudioDriver"
OUT="$ROOT/build/AudioDriverTests"
CFLAGS=(-std=gnu17 -O1 -g -Wall -Wextra -Wshadow -Wconversion -Wsign-conversion)
FRAMEWORKS=(-framework CoreAudio -framework CoreFoundation)
mkdir -p "$OUT"

SANITIZE=()
# shellcheck disable=SC2054 # the commas belong to one clang flag
case "${1:-}" in
  --asan) SANITIZE=(-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer) ;;
  --tsan) SANITIZE=(-fsanitize=thread) ;;
esac

if [ ${#SANITIZE[@]} -gt 0 ]; then
  # A plain bundle with the same Info.plist; Xcode's build variables get test values.
  BUNDLE="$OUT/sanitized/MosaicoCamMicrophone.driver"
  rm -rf "$BUNDLE"
  mkdir -p "$BUNDLE/Contents/MacOS"
  # shellcheck disable=SC2016 # $(...) are literal Xcode variables in Info.plist
  sed -e 's/\$(EXECUTABLE_NAME)/MosaicoCamMicrophone/' \
      -e 's/\$(PRODUCT_NAME)/MosaicoCamMicrophone/' \
      -e 's/\$(PRODUCT_BUNDLE_IDENTIFIER)/test.mosaicocam.audio-driver/' \
      -e 's/\$(DEVELOPMENT_LANGUAGE)/en/' \
      -e 's/\$([A-Z_]*)/0/g' \
      "$SRC/Info.plist" > "$BUNDLE/Contents/Info.plist"
  clang "${CFLAGS[@]}" ${SANITIZE[@]+"${SANITIZE[@]}"} -bundle "$SRC/MosaicoCamMicrophone.c" "${FRAMEWORKS[@]}" \
    -o "$BUNDLE/Contents/MacOS/MosaicoCamMicrophone"
else
  BUNDLE="${1:-$ROOT/build/DerivedData/Build/Products/Release/MosaicoCamMicrophone.driver}"
  if [ ! -d "$BUNDLE" ]; then
    echo "No driver at $BUNDLE. Build it first (see the usage at the top of this script)." >&2
    exit 1
  fi
fi

clang "${CFLAGS[@]}" ${SANITIZE[@]+"${SANITIZE[@]}"} "$SRC/Tests/driver_smoke.c" "${FRAMEWORKS[@]}" -o "$OUT/driver_smoke"
"$OUT/driver_smoke" "$BUNDLE"
