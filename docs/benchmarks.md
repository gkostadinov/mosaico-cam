# MosaicoCam benchmarks

Measured 2026-11-25 on an **Apple M3 Max** (48 GB), macOS 27.2.1, Xcode 27.2, using `mosaico-bench` (Release build). Each case ran 60 frames after 10 warm-up frames.

**What is measured.** Each frame runs the app's own `FrameProcessor` synchronously:

1. Core Image filters and scaling into the engine's input size.
2. Super-resolution to **3840×2160**.
3. Post-processing, then conversion to NV12 for the virtual camera.

"Total" is the per-frame cost of these stages. "Max fps" is 1000 / total. A camera delivers 25 fps, so anything under 40 ms keeps up. Person segmentation for background blur runs on its own queue in parallel and is listed separately.

**Input.** A still frame built from macOS's sample photos (`/Library/User Pictures`). Network run time does not depend on image content. Reproduce with:

```bash
build/DerivedData/Build/Products/Release/mosaico-bench --models Models --json bench-output/results.json --save bench-output/frames
scripts/bench_table.py bench-output/results.json
```

## Real-time candidates (4K output)

| Camera | Engine | SR input → output | SR ms | Total ms | Max fps | 25 fps? |
|---|---|---|---|---|---|---|
| 1280×720 | MetalFX spatial (2 passes) | 1280×720 → 3840×2160 | 2.1 | 7.0 | 142 | ✅ |
| 1280×720 | Apple ML low-latency 1.5× + MetalFX 2× | 1280×720 → 1920×1080 → 4K | 11.8 | 16.9 | 59 | ✅ |
| 1280×720 | Apple ML low-latency 2× + MetalFX 2× | 960×540 → 1920×1080 → 4K | 10.2 | 16.2 | 62 | ✅ |
| 1280×720 | **RT4KSR x3 (Core ML, GPU)** (app default) | 1280×720 → 3840×2160 | 9.2 | 13.9 | 72 | ✅ |
| 1280×720 | **SPANV2 x4 (Core ML, GPU)** | 960×540 → 3840×2160 | 23.4 | 28.1 | 36 | ✅ |
| 1280×720 | SPANV2 x4 (Core ML, GPU) | 640×360 → 2560×1440 → Lanczos 4K | 11.3 | 16.5 | 61 | ✅ |
| 1280×720 | Real-ESRGAN x4v3 (Core ML, GPU) | 480×270 → 1920×1080 → Lanczos 4K | 36.0 | 40.8 | 24.5 | ≈ (borderline) |
| 640×480 | RT4KSR x3 (Core ML, GPU) | 640×360 → 1920×1080 → Lanczos 4K | 7.6 | 12.3 | 81 | ✅ |
| 640×480 | SPANV2 x4 (Core ML, GPU) | 640×360 → 2560×1440 → Lanczos 4K | 12.3 | 16.9 | 59 | ✅ |
| 640×480 | Apple ML low-latency 2× + MetalFX | 960×540 (upsampled) → 4K | 11.1 | 16.7 | 60 | ✅ |

## Not real time

| Camera | Engine | SR input → output | SR ms | Total ms | fps |
|---|---|---|---|---|---|
| 1280×720 | Apple ML 4× (`VTSuperResolutionScaler`) | 960×540 → 3840×2160 | 142.5 | 146.8 | 6.8 |
| 1280×720 | Apple ML 4× | 1280×720 → 5120×2880 → 4K | 246.8 | 252.2 | 4.0 |
| 1280×720 | Real-ESRGAN x4v3 (GPU) | 640×360 → 2560×1440 → 4K | 60.2 | 64.7 | 15.5 |
| 1280×720 | Real-ESRGAN x4v3 (GPU) | 960×540 → 3840×2160 | 134.8 | 139.6 | 7.2 |

The Apple ML 4× rows come from a re-run after fixing the engine (see Notes). The first full run timed the same work but produced black frames.

## Neural Engine vs GPU

On this M3 Max, the GPU beat the Neural Engine for every converted model. The "Automatic" setting (`.all`) usually picks the Neural Engine, so the app defaults to **GPU**.

| Model and input | GPU ms | Neural Engine ms | Automatic ms |
|---|---|---|---|
| RT4KSR 1280×720 | 9.2 | 45.0 | 12.1 |
| SPANV2 960×540 | 23.4 | 29.3 | 37.0 |
| SPANV2 640×360 | 11.3 | 18.3 | 23.1 |
| Real-ESRGAN 480×270 | 36.0 | 41.7 | 42.2 |

The Neural Engine still matters on smaller Macs and leaves the GPU free for the app and the video call. Choose it in **Run on**.

## Background blur

Vision person segmentation (`.balanced`) takes 16–22 ms per frame. It runs on its own queue, overlapped with super-resolution, and each frame uses the newest finished mask. With blur on (`bench-output/results-blur.json`), at 1280×720:

| Engine | Total ms | Max fps |
|---|---|---|
| RT4KSR 1280×720, GPU | 13.0 | 77 |
| SPANV2 960×540, GPU | 24.9 | 40 |
| Apple ML low-latency 1.5× | 19.8 | 50 |

Before segmentation was made asynchronous, it added 12–21 ms to every frame.

## Enhancements (face image)

Input: a 1280×720 head-and-shoulders portrait, with real Vision face detection. Each row adds one option to the baseline. "Faces" and "mask" run on their own queues in parallel and are not part of "total".

| Engine | Option | Filters ms | Faces ms | Mask ms | Total ms | Max fps |
|---|---|---|---|---|---|---|
| RT4KSR 1280×720, GPU | none | 1.1 | – | – | 12.4 | 81 |
| | face light 0.8 | 1.1 | 7.2 | – | 12.4 | 81 |
| | soft skin 1.0 | 1.5 | 7.4 | – | 12.7 | 79 |
| | follow face | 1.1 | 7.2 | – | 12.3 | 81 |
| | auto exposure | 1.6 | 7.0 | – | 12.6 | 80 |
| | glow 0.5 | 1.8 | – | – | 14.0 | 72 |
| | all enhancements | 3.8 | 7.2 | – | 15.0 | 67 |
| | all + background blur | 5.1 | 11.7 | 18.5 | 16.4 | 61 |
| | all + studio background | 4.4 | 12.9 | 19.1 | 15.7 | 64 |
| SPANV2 960×540, GPU | none | 1.8 | – | – | 25.3 | 40 |
| | all + background blur | 5.0 | 13.9 | 20.0 | 28.0 | 36 |
| Apple ML low-latency 1.5× | none | 1.9 | – | – | 16.7 | 60 |
| | all + background blur | 5.1 | 10.4 | 13.7 | 18.3 | 55 |

The first two RT4KSR rows were re-run because the GPU was still settling after the live app quit (25 ms SR outliers).

Visual checks:

- Face light brightens the face without clipping.
- Soft skin keeps eyes, teeth and beard texture sharp.
- Follow face centres the face and zooms smoothly.
- Grey-world white balance was reduced to half strength within ±12% after it turned a deliberately blue-graded scene orange.
- The first version of soft skin used `CIGuidedFilter`. That filter only carries one channel (it upsamples depth or masks) and returns nothing with infinite-extent inputs, which turned faces black, so it was replaced.

## Frame generation

`VTLowLatencyFrameInterpolation` at 1280×720, BGRA, with 3 interpolation steps (phases in 1/8 increments):

| Measurement | Result |
|---|---|
| Tight loop (`--frame-gen`) | 5.5 ms at phase 0.5; 9.1–9.3 ms at phases 0.25 and 0.75 |
| Real time, synthetic 17 fps camera with ±4 ms jitter (`--frame-gen-live 17`) | 102 frames in → 152 frames out over 6.2 s = **24.5 fps**; 77–92% generated; 17–20 ms per generated frame under load; **+63 ms** added latency |
| Real time, 25 fps camera (`--frame-gen-live 25`) | Idle pass-through, 150 → 150 frames, no added latency |

With RT4KSR, the GPU has room for interpolation plus super-resolution at 25 fps (about 20 + 12 ms per 40 ms). With SPANV2 960×540 (25 ms) it gets tight (about 45 ms of GPU work per 40 ms), so use RT4KSR or Apple low-latency together with frame generation.

## Live check with the ESP-Mosaico board

Settings: 1280×720 at 25 fps, RT4KSR GPU, background blur on, Photo Booth reading the MosaicoCam camera.

- The app processed every frame it received: **SR 12–13 ms, total 18–20 ms**.
- The board delivered only **17–18 fps** in a dim room. `UVCAssistant` logged occasional MJPEG decode errors (`ffffcd9a`, about 81 KB frames, several per 10 s). That is camera- or firmware-side; the app keeps up with whatever arrives.

## Conversion accuracy

From `Models/conversion-report.json`. For each model, real photos were downsampled, upscaled, and scored by PSNR against the originals. The last column is the Core ML vs PyTorch agreement.

| Model | Input | Bicubic dB | Core ML model dB | Core ML vs PyTorch dB |
|---|---|---|---|---|
| SPANV2 x4 | 960×540 | 20.82 | 22.07 (+1.25) | 56.8 |
| SPANV2 x4 | 640×360 | 19.65 | 20.79 (+1.14) | 56.3 |
| RT4KSR x3 | 1280×720 | 22.21 | 23.23 (+1.02) | 56.8 |
| RT4KSR x3 | 640×360 | 20.07 | 21.01 (+0.94) | 56.8 |
| Real-ESRGAN x4v3 | 960×540 | 20.82 | 20.68 (−0.14) | 60.2 |

Real-ESRGAN is trained with a GAN for perceptual sharpness and denoising, not PSNR, so a small PSNR drop is expected. The test photos are 512 px stock images, so the absolute dB values are low; the differences are what count.

## Visual findings

Crops of the 4K output on a synthetic resolution chart (`--test-pattern`) and on photos:

- **Text:** RT4KSR (from the full 720p) and SPANV2 960×540 give the crispest text. Apple low-latency is close but has a slight halo. Lanczos is soft, and Apple ML 4× is soft too.
- **Fine repeating patterns:** RT4KSR adds magenta/green fringes on 1–3 px checkerboards. SPANV2 at 640×360 adds dark speckles on high-contrast text edges. Both models were trained on bicubic downscaling, not camera noise.
- **Real-ESRGAN at 480×270** washes out small text. Its input has too few pixels, and the GAN invents shapes.
- **MetalFX** at 3× shows "watercolor" artifacts. It is the fast tier only.

Pick with the preview's **Compare** split (Lanczos vs selected engine) and **Snapshot** (⌘S), which saves every stage as PNG.

## Notes

- **Apple ML 4× on macOS 27.2:**
  - It only accepts 64-bit half-float RGBA (`RGhA`) frames.
  - It leaves NaN in the alpha channel of its output, so a plain pixel-format conversion turns the frame black. The engine now converts through Core Image with alpha forced to 1.
  - Its Metal command-buffer variant also returned an empty destination, so the engine uses the completion-handler API.
- **Apple ML low-latency:** on this Mac its output is capped at 1920×1080 for every factor. Supported factors are 1.5× from ≤1280 px, 2× from ≤960 px and 4× from ≤480 px. So it always needs a second stage to reach 4K.

---

## Full table (first run, 60 frames per case)

The Apple SR 4× rows in this run produced black frames (fixed later). Their timings are of the same work.

| Camera | Engine | SR in → out | SR ms (mean / p95) | Filters ms | Post+NV12 ms | Total ms | Max fps | 25 fps? |
|---|---|---|---|---|---|---|---|---|
| 1280x720 | Lanczos | Lanczos 1280×720 → 3840×2160 | 1.5 / 4.8 | 1.3 | 3.2 | 6.0 | 166 | ✅ |
| 1280x720 | MetalFX | MetalFX 1280×720 → 3840×2160 (2 passes) | 2.1 / 3.9 | 1.8 | 3.2 | 7.0 | 142 | ✅ |
| 1280x720 | Apple LL 1.5x | Apple ML low-latency 1.5x 1280×720 → 1920×1080 + MetalFX → 3840×2160 [420v→420v] | 11.8 / 14.3 | 1.6 | 3.5 | 16.9 | 59 | ✅ |
| 1280x720 | Apple LL 2.0x | Apple ML low-latency 2.0x 960×540 → 1920×1080 + MetalFX → 3840×2160 [420v→420v] | 10.2 / 11.6 | 2.8 | 3.3 | 16.2 | 62 | ✅ |
| 1280x720 | Apple LL 4.0x | Apple ML low-latency 4.0x 480×270 → 1920×1080 + MetalFX → 3840×2160 [420v→420v] | 15.9 / 19.6 | 2.5 | 3.5 | 21.8 | 46 | ✅ |
| 1280x720 | Apple SR 4x @540p | Apple ML 4x 960×540 → 3840×2160 | 173.9 / 201.4 | 2.3 | 3.2 | 179.3 | 6 | ❌ |
| 1280x720 | Apple SR 4x @720p | Apple ML 4x 1280×720 → 5120×2880 + Lanczos → 3840×2160 | 303.9 / 354.3 | 2.7 | 3.1 | 309.7 | 3 | ❌ |
| 1280x720 | Real-ESRGAN x4v3 480x270 [all] | Real-ESRGAN x4v3 480×270 → 1920×1080 + Lanczos → 3840×2160 on Neural Engine + GPU | 42.2 / 44.2 | 2.1 | 3.1 | 47.5 | 21 | ❌ |
| 1280x720 | Real-ESRGAN x4v3 480x270 [neuralEngine] | Real-ESRGAN x4v3 480×270 → 1920×1080 + Lanczos → 3840×2160 on Neural Engine | 41.7 / 44.4 | 2.2 | 3.1 | 47.0 | 21 | ❌ |
| 1280x720 | Real-ESRGAN x4v3 480x270 [gpu] | Real-ESRGAN x4v3 480×270 → 1920×1080 + Lanczos → 3840×2160 on GPU | 36.0 / 42.7 | 1.7 | 3.2 | 40.8 | 24 | ≈ |
| 1280x720 | Real-ESRGAN x4v3 640x360 [all] | Real-ESRGAN x4v3 640×360 → 2560×1440 + Lanczos → 3840×2160 on Neural Engine + GPU | 71.8 / 74.6 | 1.4 | 3.1 | 76.3 | 13 | ❌ |
| 1280x720 | Real-ESRGAN x4v3 640x360 [neuralEngine] | Real-ESRGAN x4v3 640×360 → 2560×1440 + Lanczos → 3840×2160 on Neural Engine | 71.7 / 74.1 | 1.5 | 3.1 | 76.3 | 13 | ❌ |
| 1280x720 | Real-ESRGAN x4v3 640x360 [gpu] | Real-ESRGAN x4v3 640×360 → 2560×1440 + Lanczos → 3840×2160 on GPU | 60.2 / 73.6 | 1.3 | 3.1 | 64.7 | 15 | ❌ |
| 1280x720 | Real-ESRGAN x4v3 960x540 [all] | Real-ESRGAN x4v3 960×540 → 3840×2160 on Neural Engine + GPU | 155.3 / 158.9 | 1.6 | 3.1 | 160.1 | 6 | ❌ |
| 1280x720 | Real-ESRGAN x4v3 960x540 [neuralEngine] | Real-ESRGAN x4v3 960×540 → 3840×2160 on Neural Engine | 155.7 / 158.0 | 1.6 | 3.2 | 160.4 | 6 | ❌ |
| 1280x720 | Real-ESRGAN x4v3 960x540 [gpu] | Real-ESRGAN x4v3 960×540 → 3840×2160 on GPU | 134.8 / 163.3 | 1.6 | 3.1 | 139.6 | 7 | ❌ |
| 1280x720 | RT4KSR x3 640x360 [all] | RT4KSR x3 640×360 → 1920×1080 + Lanczos → 3840×2160 on Neural Engine + GPU | 3.9 / 7.4 | 1.7 | 3.1 | 8.8 | 114 | ✅ |
| 1280x720 | RT4KSR x3 640x360 [neuralEngine] | RT4KSR x3 640×360 → 1920×1080 + Lanczos → 3840×2160 on Neural Engine | 16.1 / 18.7 | 1.4 | 3.1 | 20.6 | 49 | ✅ |
| 1280x720 | RT4KSR x3 640x360 [gpu] | RT4KSR x3 640×360 → 1920×1080 + Lanczos → 3840×2160 on GPU | 4.1 / 7.6 | 1.7 | 3.3 | 9.0 | 111 | ✅ |
| 1280x720 | RT4KSR x3 1280x720 [all] | RT4KSR x3 1280×720 → 3840×2160 on Neural Engine + GPU | 12.1 / 14.0 | 1.1 | 3.2 | 16.3 | 61 | ✅ |
| 1280x720 | RT4KSR x3 1280x720 [neuralEngine] | RT4KSR x3 1280×720 → 3840×2160 on Neural Engine | 45.0 / 46.0 | 1.8 | 3.2 | 50.0 | 20 | ❌ |
| 1280x720 | RT4KSR x3 1280x720 [gpu] | RT4KSR x3 1280×720 → 3840×2160 on GPU | 9.2 / 12.2 | 1.5 | 3.2 | 13.9 | 72 | ✅ |
| 1280x720 | SPANV2 x4 480x270 [all] | SPANV2 x4 480×270 → 1920×1080 + Lanczos → 3840×2160 on Neural Engine + GPU | 15.7 / 19.0 | 3.4 | 3.3 | 22.5 | 45 | ✅ |
| 1280x720 | SPANV2 x4 480x270 [neuralEngine] | SPANV2 x4 480×270 → 1920×1080 + Lanczos → 3840×2160 on Neural Engine | 15.7 / 19.1 | 2.7 | 3.2 | 21.6 | 46 | ✅ |
| 1280x720 | SPANV2 x4 480x270 [gpu] | SPANV2 x4 480×270 → 1920×1080 + Lanczos → 3840×2160 on GPU | 6.7 / 8.2 | 1.6 | 3.3 | 11.6 | 86 | ✅ |
| 1280x720 | SPANV2 x4 640x360 [all] | SPANV2 x4 640×360 → 2560×1440 + Lanczos → 3840×2160 on Neural Engine + GPU | 23.1 / 33.6 | 1.5 | 3.1 | 27.8 | 36 | ✅ |
| 1280x720 | SPANV2 x4 640x360 [neuralEngine] | SPANV2 x4 640×360 → 2560×1440 + Lanczos → 3840×2160 on Neural Engine | 18.3 / 21.5 | 1.9 | 3.2 | 23.5 | 43 | ✅ |
| 1280x720 | SPANV2 x4 640x360 [gpu] | SPANV2 x4 640×360 → 2560×1440 + Lanczos → 3840×2160 on GPU | 11.3 / 13.3 | 2.0 | 3.2 | 16.5 | 61 | ✅ |
| 1280x720 | SPANV2 x4 960x540 [all] | SPANV2 x4 960×540 → 3840×2160 on Neural Engine + GPU | 37.0 / 43.1 | 1.7 | 3.1 | 41.8 | 24 | ≈ |
| 1280x720 | SPANV2 x4 960x540 [neuralEngine] | SPANV2 x4 960×540 → 3840×2160 on Neural Engine | 29.3 / 38.0 | 1.8 | 3.2 | 34.3 | 29 | ✅ |
| 1280x720 | SPANV2 x4 960x540 [gpu] | SPANV2 x4 960×540 → 3840×2160 on GPU | 23.4 / 27.4 | 1.5 | 3.2 | 28.1 | 36 | ✅ |
| 640x480 | Lanczos | Lanczos 1280×720 → 3840×2160 | 0.7 / 2.4 | 1.3 | 3.1 | 5.1 | 195 | ✅ |
| 640x480 | MetalFX | MetalFX 1280×720 → 3840×2160 (2 passes) | 2.5 / 4.3 | 2.5 | 3.3 | 8.2 | 122 | ✅ |
| 640x480 | Apple LL 1.5x | Apple ML low-latency 1.5x 1280×720 → 1920×1080 + MetalFX → 3840×2160 [420v→420v] | 12.0 / 15.0 | 2.0 | 3.3 | 17.4 | 58 | ✅ |
| 640x480 | Apple LL 2.0x | Apple ML low-latency 2.0x 960×540 → 1920×1080 + MetalFX → 3840×2160 [420v→420v] | 11.1 / 14.2 | 2.4 | 3.3 | 16.7 | 60 | ✅ |
| 640x480 | Apple LL 4.0x | Apple ML low-latency 4.0x 480×270 → 1920×1080 + MetalFX → 3840×2160 [420v→420v] | 16.3 / 19.2 | 2.3 | 3.3 | 22.0 | 45 | ✅ |
| 640x480 | Apple SR 4x @540p | Apple ML 4x 960×540 → 3840×2160 | 171.3 / 200.1 | 1.9 | 3.1 | 176.3 | 6 | ❌ |
| 640x480 | Apple SR 4x @720p | Apple ML 4x 1280×720 → 5120×2880 + Lanczos → 3840×2160 | 296.5 / 358.2 | 3.1 | 3.2 | 302.7 | 3 | ❌ |
| 640x480 | Real-ESRGAN x4v3 480x270 [all] | Real-ESRGAN x4v3 480×270 → 1920×1080 + Lanczos → 3840×2160 on Neural Engine + GPU | 42.4 / 44.9 | 2.1 | 3.1 | 47.6 | 21 | ❌ |
| 640x480 | Real-ESRGAN x4v3 480x270 [neuralEngine] | Real-ESRGAN x4v3 480×270 → 1920×1080 + Lanczos → 3840×2160 on Neural Engine | 42.3 / 44.5 | 1.8 | 3.1 | 47.2 | 21 | ❌ |
| 640x480 | Real-ESRGAN x4v3 480x270 [gpu] | Real-ESRGAN x4v3 480×270 → 1920×1080 + Lanczos → 3840×2160 on GPU | 33.4 / 42.6 | 1.6 | 3.2 | 38.2 | 26 | ✅ |
| 640x480 | Real-ESRGAN x4v3 640x360 [all] | Real-ESRGAN x4v3 640×360 → 2560×1440 + Lanczos → 3840×2160 on Neural Engine + GPU | 71.6 / 74.5 | 1.1 | 3.2 | 75.9 | 13 | ❌ |
| 640x480 | Real-ESRGAN x4v3 640x360 [neuralEngine] | Real-ESRGAN x4v3 640×360 → 2560×1440 + Lanczos → 3840×2160 on Neural Engine | 71.6 / 75.0 | 1.2 | 3.1 | 75.9 | 13 | ❌ |
| 640x480 | Real-ESRGAN x4v3 640x360 [gpu] | Real-ESRGAN x4v3 640×360 → 2560×1440 + Lanczos → 3840×2160 on GPU | 55.5 / 67.2 | 1.5 | 3.1 | 60.1 | 17 | ❌ |
| 640x480 | Real-ESRGAN x4v3 960x540 [all] | Real-ESRGAN x4v3 960×540 → 3840×2160 on Neural Engine + GPU | 154.7 / 159.2 | 0.9 | 3.1 | 158.7 | 6 | ❌ |
| 640x480 | Real-ESRGAN x4v3 960x540 [neuralEngine] | Real-ESRGAN x4v3 960×540 → 3840×2160 on Neural Engine | 155.7 / 156.9 | 1.4 | 3.1 | 160.2 | 6 | ❌ |
| 640x480 | Real-ESRGAN x4v3 960x540 [gpu] | Real-ESRGAN x4v3 960×540 → 3840×2160 on GPU | 125.7 / 151.6 | 1.4 | 3.1 | 130.3 | 8 | ❌ |
| 640x480 | RT4KSR x3 640x360 [all] | RT4KSR x3 640×360 → 1920×1080 + Lanczos → 3840×2160 on Neural Engine + GPU | 6.5 / 8.4 | 1.3 | 3.4 | 11.2 | 89 | ✅ |
| 640x480 | RT4KSR x3 640x360 [neuralEngine] | RT4KSR x3 640×360 → 1920×1080 + Lanczos → 3840×2160 on Neural Engine | 18.3 / 20.3 | 2.0 | 3.1 | 23.4 | 43 | ✅ |
| 640x480 | RT4KSR x3 640x360 [gpu] | RT4KSR x3 640×360 → 1920×1080 + Lanczos → 3840×2160 on GPU | 7.6 / 10.2 | 1.4 | 3.4 | 12.3 | 81 | ✅ |
| 640x480 | RT4KSR x3 1280x720 [all] | RT4KSR x3 1280×720 → 3840×2160 on Neural Engine + GPU | 12.2 / 14.1 | 1.2 | 3.1 | 16.5 | 61 | ✅ |
| 640x480 | RT4KSR x3 1280x720 [neuralEngine] | RT4KSR x3 1280×720 → 3840×2160 on Neural Engine | 44.4 / 45.2 | 2.4 | 3.1 | 49.9 | 20 | ❌ |
| 640x480 | RT4KSR x3 1280x720 [gpu] | RT4KSR x3 1280×720 → 3840×2160 on GPU | 11.7 / 14.5 | 1.4 | 3.2 | 16.3 | 61 | ✅ |
| 640x480 | SPANV2 x4 480x270 [all] | SPANV2 x4 480×270 → 1920×1080 + Lanczos → 3840×2160 on Neural Engine + GPU | 17.4 / 19.9 | 2.5 | 3.3 | 23.2 | 43 | ✅ |
| 640x480 | SPANV2 x4 480x270 [neuralEngine] | SPANV2 x4 480×270 → 1920×1080 + Lanczos → 3840×2160 on Neural Engine | 17.1 / 19.8 | 2.6 | 3.3 | 23.1 | 43 | ✅ |
| 640x480 | SPANV2 x4 480x270 [gpu] | SPANV2 x4 480×270 → 1920×1080 + Lanczos → 3840×2160 on GPU | 9.3 / 12.1 | 1.7 | 3.4 | 14.4 | 69 | ✅ |
| 640x480 | SPANV2 x4 640x360 [all] | SPANV2 x4 640×360 → 2560×1440 + Lanczos → 3840×2160 on Neural Engine + GPU | 20.4 / 25.0 | 1.4 | 3.1 | 24.9 | 40 | ✅ |
| 640x480 | SPANV2 x4 640x360 [neuralEngine] | SPANV2 x4 640×360 → 2560×1440 + Lanczos → 3840×2160 on Neural Engine | 17.0 / 20.2 | 1.7 | 3.1 | 21.8 | 46 | ✅ |
| 640x480 | SPANV2 x4 640x360 [gpu] | SPANV2 x4 640×360 → 2560×1440 + Lanczos → 3840×2160 on GPU | 12.3 / 13.8 | 1.2 | 3.4 | 16.9 | 59 | ✅ |
| 640x480 | SPANV2 x4 960x540 [all] | SPANV2 x4 960×540 → 3840×2160 on Neural Engine + GPU | 34.9 / 37.9 | 1.5 | 3.1 | 39.5 | 25 | ✅ |
| 640x480 | SPANV2 x4 960x540 [neuralEngine] | SPANV2 x4 960×540 → 3840×2160 on Neural Engine | 27.5 / 29.4 | 2.5 | 3.1 | 33.1 | 30 | ✅ |
| 640x480 | SPANV2 x4 960x540 [gpu] | SPANV2 x4 960×540 → 3840×2160 on GPU | 23.0 / 28.5 | 1.1 | 3.1 | 27.2 | 37 | ✅ |
