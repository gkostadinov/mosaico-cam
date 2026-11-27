#!/bin/bash
# Benchmarks DeepFilterNet3 on this Mac through the app's wrapper (App/Audio/DeepFilterNet.swift):
# synthesizes speech with `say`, mixes in white/pink noise and a fan hum, enhances it frame by
# frame and reports the real-time factor, the time per 10 ms frame and the noise reduction.
# Everything goes to build/dfn-bench/ (listen to noisy.wav and enhanced-*.wav).
#
#   scripts/bench_deepfilternet.sh            # 5 dB SNR
#   scripts/bench_deepfilternet.sh --snr 0
set -euo pipefail
cd "$(dirname "$0")/.."

[ -f Models/DeepFilterNet/libdeepfilter.dylib ] || scripts/build_deepfilternet.sh
OUT=build/dfn-bench
mkdir -p "$OUT"
# The wrapper also looks next to the executable when it isn't in an app bundle.
cp Models/DeepFilterNet/libdeepfilter.dylib Models/DeepFilterNet/DeepFilterNet3_onnx.tar.gz "$OUT/"

if [ ! -f "$OUT/speech.wav" ]; then
  say -o "$OUT/speech.wav" --file-format=WAVE --data-format=LEF32@48000 \
    "Hi everyone, thanks for joining the call today. [[slnc 1200]] \
     Let's go over the plan for this week's release. [[slnc 1200]] \
     The new noise suppression runs entirely on this Mac, in real time. [[slnc 1200]] \
     If you can still hear the fan behind me, please let me know."
fi

xcrun swiftc -O -parse-as-library App/Audio/DeepFilterNet.swift scripts/bench_deepfilternet.swift -o "$OUT/dfn-bench"
"$OUT/dfn-bench" "$OUT/speech.wav" "$@"
