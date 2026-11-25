#!/bin/bash
# Downloads the super-resolution weights and converts them to Core ML into Models/.
# Rebuild the app afterwards; its build phase compiles Models/*.mlpackage into the bundle.
#
#   scripts/convert_models.sh                      # all models, default input sizes
#   scripts/convert_models.sh --models spanv2-x4 --sizes 640x360
#   scripts/convert_models.sh --denoise 0.3        # Real-ESRGAN: more denoising
set -euo pipefail
cd "$(dirname "$0")/.."

command -v uv >/dev/null || { echo "Needs uv (https://docs.astral.sh/uv/): brew install uv" >&2; exit 1; }
[ -x .venv/bin/python ] || uv venv --python 3.12 .venv
uv pip install --quiet --python .venv/bin/python -r scripts/requirements.txt

mkdir -p Models/downloads
fetch() { # url file sha256
  local out="Models/downloads/$2"
  [ -f "$out" ] || curl -fL --retry 3 -o "$out" "$1"
  echo "$3  $out" | shasum -a 256 -c --quiet - || { echo "Checksum mismatch for $out" >&2; exit 1; }
}
fetch https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesr-general-x4v3.pth \
  realesr-general-x4v3.pth 8dc7edb9ac80ccdc30c3a5dca6616509367f05fbc184ad95b731f05bece96292
fetch https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesr-general-wdn-x4v3.pth \
  realesr-general-wdn-x4v3.pth 1641f8c4464b9f097c9fdda5589273713f67cf59f3d909e0bd688f0cee269dca
fetch https://github.com/Amazingren/NTIRE2026_ESR/raw/main/model_zoo/team22_spanv2_c2.pth \
  team22_spanv2_c2.pth fca2743272b8a7fb32931ed3287454173c7d209f204cb2f58084ee868414d371
fetch https://github.com/eduardzamfir/RT4KSR/raw/main/code/checkpoints/rt4ksr_x3.pth \
  rt4ksr_x3.pth 13229f15a7f3897096ab0ee92b7c3d3c64fd59b4e558fea3248147cec225e65e

# Accuracy check: macOS ships small sample photos in /Library/User Pictures.
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
i=0
for f in "/Library/User Pictures/Nature/"*.heic "/Library/User Pictures/Animals/"*.heic "/Library/User Pictures/Flowers/"*.heic; do
  [ -f "$f" ] || continue
  i=$((i + 1))
  sips -s format png "$f" --out "$TEST_DIR/$(printf %02d $i).png" >/dev/null 2>&1 || true
done
CHECK=()
if ls "$TEST_DIR"/*.png >/dev/null 2>&1; then CHECK=(--test-images "$TEST_DIR"/*.png); fi

.venv/bin/python -I scripts/convert_models.py "${CHECK[@]}" "$@"
