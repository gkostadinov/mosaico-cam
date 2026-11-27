# MosaicoCam

A native macOS webcam app with live filters, face-aware enhancements and real-time super-resolution to 4K, plus a microphone cleaned up by a neural network. It publishes both, as a virtual camera and a virtual microphone that FaceTime, Zoom, Teams, Photo Booth and browsers can use.

![MosaicoCam with the built-in test pattern: the picture on its stage, the floating controls and the Picture tab](docs/screenshots/picture.png)

It was built for the **ESP-Mosaico** USB webcam (an ESP32-based board) and works with any camera the Mac can see.

## Features

- **Capture** from the board's UVC stream ("ESP-Mosaico Camera", MJPEG 1280×720 or 640×480 at 25 fps), any other camera, or a built-in test pattern.
- **Live filters** on the GPU with Core Image:
  - look presets
  - exposure, brightness, contrast, saturation, vibrance, warmth, tint, vignette and glow
  - **temporal denoise** (Apple's multi-frame video noise filter: noise averages away over frames, skin and hair texture stay) and sharpen
  - mirror, rotate, zoom, and fill or fit framing
- **Enhancements** using on-device Vision:
  - **follow face**: smoothed auto pan and zoom, with dead zones
  - **face light**
  - **soft skin**: edge-aware
  - **auto exposure** and **auto white balance**
  - **backgrounds** (person segmentation): blur, dim, studio, colour or your own image
- **Frame generation**: interpolates a slower camera (e.g. 17 fps) up to a steady 25 fps with Apple's ML frame interpolation.
- **Super-resolution to 3840×2160** in real time. The engine is your choice: MetalFX, Apple's ML super-resolution, or a neural network converted to Core ML (SPANV2, RT4KSR or Real-ESRGAN). The measured frame rate shows on the preview.
- **Virtual camera**: a CoreMediaIO Camera Extension publishes the result as a camera named **"MosaicoCam"**. Apps can choose 4K, 1440p, 1080p or 720p.
- **Microphone**: picks up the board's USB microphone ("ESP-Mosaico Microphone") or any other, cleans it up, and publishes it as a microphone named **"MosaicoCam Microphone"**:
  - **neural noise removal**: [DeepFilterNet 3](https://github.com/Rikorose/DeepFilterNet) (full-band 48 kHz speech enhancement) or the lighter [RNNoise](https://github.com/xiph/rnnoise), with a strength control
  - **auto level**: steady speech level, driven by the network's voice detection so pauses aren't pumped up; a −1 dBFS limiter
  - **clean-up**: 80 Hz low cut, 50/60 Hz hum removal with harmonics, a gate between sentences, a presence lift for clarity
  - live meters, and it runs only while an app records the microphone

## Screenshots

| | |
|---|---|
| ![First launch: the setup checklist](docs/screenshots/welcome.png) | ![Enhance: framing, face, background, motion](docs/screenshots/enhance.png) |
| ![Voice: the microphone, noise removal, level and clean-up](docs/screenshots/voice.png) | ![Output: the virtual camera and microphone, super-resolution](docs/screenshots/output.png) |

## How it works

```
 ESP-Mosaico ──UVC/MJPEG──▶ AVCaptureSession (BGRA)
                              │
                              ▼
        Vision person mask ─▶ Core Image filters, framing, zoom ─▶ SR input (e.g. 960×540)
                                                                     │
                     MetalFX │ Apple VT super-resolution │ Core ML (ANE/GPU)
                                                                     ▼
                                     sharpen / compare ─▶ 3840×2160 BGRA ─▶ preview
                                                                     │ VTPixelTransfer → NV12
                                                                     ▼
       CMIO sink stream (CMSimpleQueue) ─▶ Camera Extension ─▶ source stream ─▶ FaceTime, Zoom, Photo Booth…
```

## Status

MosaicoCam is an early, build-it-yourself project:

- Signed and notarized builds are on the [Releases](https://github.com/gkostadinov/mosaico-cam/releases) page. They leave out the neural super-resolution models (research-only training data); convert them with `scripts/convert_models.sh` to use them, or use MetalFX or Apple's super-resolution. To build it yourself, you need your own Apple developer team (see [Signing](#signing)).
- It is developed and measured on one Mac, an M3 Max with macOS 27.2. Other Apple Silicon Macs should work, at different speeds.
- The optional neural models were trained on research-only datasets; see [Licence](#licence).

## Requirements

- An Apple Silicon Mac with macOS 26 or later. Apple's ML super-resolution APIs need 26; the project is developed on macOS 27.2.
- Xcode 26 or later. Developed with Xcode 27.2.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`). `MosaicoCam.xcodeproj` is generated from `project.yml` and isn't committed.
- An Apple developer team; the free Apple ID team was not tested. The camera is a system extension, so it must be signed with a provisioning profile that has the System Extension capability. See [Signing](#signing).
- Optional, to convert the neural models: [uv](https://docs.astral.sh/uv/). It installs Python 3.12, PyTorch and coremltools into `.venv/`.

## Quick start

```bash
cp Config/Local.xcconfig.example Config/Local.xcconfig   # then set your team ID and bundle ID prefix in it
scripts/convert_models.sh   # optional: download + convert the Core ML super-resolution models (~1 min)
scripts/build_deepfilternet.sh   # optional: DeepFilterNet 3 for the microphone (needs Rust; ~1 min)
scripts/install.sh          # generate the Xcode project, build (Release), copy to /Applications, open
```

When MosaicoCam opens for the first time:

1. Allow **camera access** when macOS asks.
2. The app asks macOS to install its camera extension, and macOS shows **"System Extension Blocked"**. Open **System Settings → General → Login Items & Extensions → Camera Extensions** and switch **MosaicoCam** on. Older macOS versions show this under **Privacy & Security → Allow**.
3. Open Photo Booth (or FaceTime, Zoom or a browser) and choose **Camera → MosaicoCam**.

The camera shows a "MosaicoCam: open the app" card whenever the app is not sending frames.

For the microphone, press **Install microphone…** in the Microphone section (macOS asks for an administrator's password: Core Audio drivers live in `/Library/Audio/Plug-Ins/HAL`), allow **microphone access** when asked, and choose **MosaicoCam Microphone** as the microphone in your call app.

To use the ESP-Mosaico board, turn on **Tools → Webcam** on its screen. The app switches to it automatically when it appears; turn this off with "Switch to ESP-Mosaico when it appears". It matches the board by name ("ESP-Mosaico Camera"; older firmware used a lowercase "c") or by USB ID 303A:8102. With no camera attached, pick **Test pattern** to try everything.

## Signing

The extension only activates when all of these hold:

- The app and the extension are signed by the **same team**.
- The app's provisioning profile grants `com.apple.developer.system-extension.install`.
- The app runs from **/Applications**.

The project uses Xcode automatic signing. Your team ID and a bundle ID prefix go in `Config/Local.xcconfig`, which is git-ignored and included by `Config/Signing.xcconfig`:

```
DEVELOPMENT_TEAM = ABCDE12345
MOSAICO_BUNDLE_ID_PREFIX = com.yourname
```

Everything else is derived from those two values (`TEAM` is your team ID, `PREFIX` your prefix):

| | Bundle ID | Entitlements |
|---|---|---|
| App | `PREFIX.mosaicocam` | `system-extension.install`, `device.camera` (hardened runtime), app group `TEAM.PREFIX.mosaicocam` |
| Camera extension | `PREFIX.mosaicocam.camera-extension` | App Sandbox, same app group; Mach service `TEAM.PREFIX.mosaicocam.camera-extension` |

`scripts/install.sh` runs `xcodebuild -allowProvisioningUpdates -allowProvisioningDeviceRegistration`. On the first build this registers the bundle IDs and this Mac with the team and creates a "Mac Team Provisioning Profile". Xcode must be signed in to the team's Apple ID (**Xcode → Settings → Accounts**).

Pick the prefix once. A different prefix makes a different extension, which needs its own approval; remove the old one first with **Remove** in the app.

For distribution to other Macs, sign with a Developer ID Application certificate and a Developer ID provisioning profile that has the System Extension capability, then notarize. Nothing here needs SIP changes or `systemextensionsctl developer`.

macOS only replaces an installed extension when its `CFBundleVersion` changes. `install.sh` stamps a new build number (yyyyMMddHHmm) only when `CameraExtension/` or `Shared/` changed since the last install, so app-only updates leave the running extension alone. On launch from /Applications, the app installs or updates the extension if the bundled build differs from the active one. An update needs no new approval.

**After an install or update, restart apps that use the camera.** On macOS 27.2, a process only sees camera-extension devices that were active when it started using the camera system. MosaicoCam relaunches itself once after an install or update, and shows **Relaunch to connect** if it still can't reach the camera. FaceTime, Zoom, Photo Booth and browsers that were open lose the MosaicoCam camera until you restart them.

## Microphone

```
 ESP-Mosaico ──USB audio (48 kHz)──▶ MosaicoCam ──▶ filter thread, 10 ms frames:
                                                     low cut → hum notches → DeepFilterNet 3 / RNNoise
                                                     → gate → clarity → auto level → −1 dBFS limiter
                                                                         │
            FaceTime, Zoom, browsers ◀── "MosaicoCam Microphone" ◀── hidden feed (loopback driver)
```

- **Only while it's used:** MosaicoCam opens the microphone only while an app records "MosaicoCam Microphone" (or while you set it up with "Listen now"), so the Mac's microphone light means your voice is going somewhere.
- **Noise removal:** [DeepFilterNet 3](https://github.com/Rikorose/DeepFilterNet) is a full-band 48 kHz neural speech enhancer. It is built by `scripts/build_deepfilternet.sh`; without it, the lighter [RNNoise](https://github.com/xiph/rnnoise) is used. The strength sets how far noise may be turned down.
- **Auto level** follows your voice only while the network hears speech, so pauses aren't pumped up. It climbs at 6 dB/s, or 20 dB/s when far below the target.
- **Clean-up:** an 80 Hz low cut, notches at 50 or 60 Hz and three harmonics, an 18 dB gate between sentences, and a presence lift.
- **Clocks:** the microphone and the virtual microphone run on different clocks. The feed keeps 20 ms buffered by dropping or repeating one sample now and then, which covers differences of up to 0.1 %.
- **Driver:** a Core Audio server plug-in (`AudioDriver/`) with a visible input ("MosaicoCam Microphone") and a hidden output, the feed. **Install microphone…** in the app copies it into `/Library/Audio/Plug-Ins/HAL` (macOS asks for an administrator's password). `scripts/install_audio_driver.sh` and `scripts/uninstall_audio_driver.sh` do the same from a terminal, and `AudioDriver/Tests/run_smoke.sh` tests the driver without installing it.

Measured on an M3 Max (`scripts/bench_deepfilternet.sh`: speech with white, pink and fan noise mixed in at 5 dB SNR):

| Engine | Time per 10 ms of audio | Added delay | Noise between words | Estimated SNR |
|---|---|---|---|---|
| DeepFilterNet 3 | 0.26 ms | 30 ms | −42 dB | 5 → 47 dB |
| RNNoise | 0.12 ms | 10 ms | −7 to −9 dB | 5.5 → 12 dB |

## Super-resolution engines

| Engine (Super-resolution → Engine) | What it does | 1280×720 camera → 4K on M3 Max |
|---|---|---|
| Off (Lanczos resize) | GPU Lanczos resampling, no added detail | 6 ms per frame |
| Fast: MetalFX | `MTLFXSpatialScaler`, edge-adaptive, two passes above 2× | 7 ms; shows "watercolor" artifacts at 3× |
| Apple ML low-latency | `VTLowLatencySuperResolutionScaler` (VideoToolbox, macOS 26+), built for video calls, then MetalFX to 4K | 17 ms. Its output is capped at 1920×1080: 1.5× from ≤1280 px, 2× from ≤960 px, 4× from ≤480 px. |
| **Neural network (Core ML)** (default) | A converted network (RT4KSR, SPANV2 or Real-ESRGAN), then Lanczos to the exact output size | RT4KSR 14 ms, SPANV2 28 ms, Real-ESRGAN 41 ms at 480×270 |
| Apple ML 4x (slow) | `VTSuperResolutionScaler`, 4×, multi-frame | 147 ms (about 6 fps). Built for offline video editing; macOS may download its model first ("Download Apple model"). |

If an engine can't start (for example no model installed), the app falls back to Apple ML low-latency, then MetalFX, and says so in the overlay.

**Match model size to camera** (on by default) picks the selected model family's input size that the camera fills. For example, RT4KSR runs at 1280×720 for a 720p camera and at 640×360 for 640×480. If a size can't keep up with the camera's frame rate for 3 seconds, the app steps down to the next smaller size. **Run on** defaults to the GPU, which was faster than the Neural Engine for all of these models on the M3 Max (see the benchmarks).

Neural models (converted by `scripts/convert_models.sh`; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for licences):

| Model | Params | Trained on | Licence |
|---|---|---|---|
| **SPANV2 x4**: NTIRE 2026 efficient-SR winner (XiaomiMM) | 0.14 M | bicubic downscaling | MIT code; research-only datasets |
| **RT4KSR x3**: NTIRE 2023 real-time 4K SR (Zamfir et al.); default | 0.06 M | bicubic | Apache-2.0 code |
| **Real-ESRGAN realesr-general-x4v3**: blur, noise and JPEG degradations, `--denoise` blend with the `wdn` weights | 1.2 M | real-world degradations | BSD-3 code |

The preview overlay shows output fps, camera fps, skipped frames and per-stage times: SR, filters, blur mask, and post (sharpen, compare, NV12 conversion). **Compare** splits the preview: plain Lanczos on the left, the selected engine on the right. **Snapshot** (⌘S) saves the camera frame, the filtered SR input, a Lanczos reference, the SR output and the final frame as PNGs in `~/Pictures/MosaicoCam/<time>/`.

## Enhancements

Everything is in the **Enhance** and **Background** sections. All of it runs before super-resolution, so the upscaler sharpens the result: for example, the zoomed crop that follow face picks.

| Option | How it works | Cost on M3 Max (RT4KSR at 4K) |
|---|---|---|
| Follow face | `VNDetectFaceRectanglesRequest`. The crop keeps all faces in frame with headroom. Movements inside a dead zone (7% position, 10% size) are ignored, and larger ones are followed with an exponential ease (Speed slider). After a face is lost, the framing is held for 1.5 s, then returns to the full picture. | about 0 ms in the frame path. Face detection takes 7 ms on its own queue in parallel. |
| Face light | Gamma lift and shadow recovery inside a feathered ellipse around each face, so highlights don't clip | < 1 ms |
| Soft skin | Blends a blurred copy only where local contrast is low (skin) and only inside the face mask; eyes, brows, teeth and hair stay sharp | < 1 ms |
| Auto exposure | Measures the face (or the scene centre) every other frame. Brightens with a gamma curve, never clipping; darkens linearly; eased over about 0.8 s; limited to ±1.2 EV. | < 1 ms |
| Auto white balance | Grey-world estimate at half strength within ±12%, eased over 1.5 s, so deliberately coloured scenes are only nudged | < 1 ms |
| Glow | `CIBloom` soft light | about 1 ms |
| Background blur / dim / studio / colour / image | `VNGeneratePersonSegmentationRequest` (balanced) mask, feathered, composited over the chosen backdrop | about 1 ms in the frame path. The mask takes about 19 ms on its own queue in parallel. |
| All of the above, plus background blur | | **16.4 ms per frame (61 fps)**; SPANV2 960×540: 28.0 ms (36 fps) |

Face detection and segmentation run on their own queues, and each frame uses the newest finished result (at most one frame old), so they don't add to the frame time.

## Frame generation

When the camera delivers fewer than 25 fps (the ESP-Mosaico gave about 17 fps in a dim room), **Enhance → Frame generation** fills in the missing frames:

- `VTLowLatencyFrameInterpolation` (VideoToolbox, macOS 26+) interpolates between the last two camera frames at camera resolution, before filters and super-resolution.
- A steady 25 fps output clock runs one camera interval behind real time, so every output moment lies between two real frames. Phases are snapped to 1/8 steps.
- If the camera already delivers about 25 fps (≥ 23 fps), frames pass straight through with no extra delay. The overlay shows "Frame generation idle".

Measured with a jittery synthetic 17 fps camera (`mosaico-bench --frame-gen-live 17`): **24.5–25 fps out**, 80–90% of output frames generated, **+63 ms latency** (one camera interval) and 17–20 ms per generated frame. In a tight loop, the interpolator takes 5.5 ms at phase ½ and 9 ms at ¼ or ¾ (`--frame-gen`). It is off by default because it adds delay; turn it on for smoothness at low camera frame rates.

## Measured performance

Measured on an M3 Max with macOS 27.2.1, 3840×2160 output, 60 frames per case, with the app's own pipeline. "Total" includes filters, super-resolution and the NV12 conversion. Full tables, the Neural Engine vs GPU comparison, background-blur numbers and conversion accuracy are in [docs/benchmarks.md](docs/benchmarks.md).

| Camera | Engine | Total ms per frame | Max fps | 25 fps? |
|---|---|---|---|---|
| 1280×720 | RT4KSR x3, 1280×720 → 4K, GPU (default) | 13.9 | 72 | ✅ |
| 1280×720 | SPANV2 x4, 960×540 → 4K, GPU | 28.1 | 36 | ✅ |
| 1280×720 | Apple ML low-latency 1.5× + MetalFX | 16.9 | 59 | ✅ |
| 1280×720 | MetalFX | 7.0 | 142 | ✅ |
| 1280×720 | Real-ESRGAN x4v3, 480×270 → 1080p → 4K, GPU | 40.8 | 24.5 | ≈ |
| 1280×720 | Real-ESRGAN x4v3, 960×540 → 4K, GPU | 139.6 | 7.2 | ❌ |
| 1280×720 | Apple ML 4×, 960×540 → 4K | 146.8 | 6.8 | ❌ |
| 640×480 | RT4KSR x3, 640×360 → 1080p → 4K, GPU | 12.3 | 81 | ✅ |
| 640×480 | SPANV2 x4, 640×360 → 1440p → 4K, GPU | 16.9 | 59 | ✅ |

- **Background blur:** person segmentation takes 16–22 ms but runs in parallel with super-resolution. With blur on, RT4KSR still totals 13 ms per frame (77 fps).
- **Live test with the ESP-Mosaico board:** RT4KSR with blur processed every frame in 18–20 ms. The board itself delivered about 17.6 fps in a dim room; `UVCAssistant` logged occasional corrupt MJPEG frames. Photo Booth showed the processed MosaicoCam stream.
- **Quality, in short:** RT4KSR at 720p and SPANV2 at 540p give the crispest text. Both add some artifacts on extreme synthetic patterns, because they were trained on bicubic downscaling rather than real camera noise. Real-ESRGAN denoises strongly but smears small text at real-time input sizes. Use **Compare** and **Snapshot** to judge on your own scene.

**Where the models stand.** The best published real-time models (the NTIRE 2023–2026 efficient and real-time SR winners) fit the 40 ms budget at 540p–720p input. The public weights are trained on bicubic downscaling of research-only datasets. A model fine-tuned on real webcam degradations (MJPEG blocking, sensor noise) with Real-ESRGAN's degradation pipeline would be the next quality step; the conversion script accepts any such PyTorch weights with small changes.


## Model conversion

`scripts/convert_models.sh`:

1. Creates `.venv` with Python 3.12 and the pinned packages in `scripts/requirements.txt`.
2. Downloads the original weights into `Models/downloads/` and checks their SHA-256.
3. Runs `scripts/convert_models.py`, which:
   - re-implements each network's inference graph in plain PyTorch, with no third-party Python imported (RT4KSR's re-parameterisable blocks are folded into single 3×3 convolutions);
   - converts each network with coremltools to an ML Program with fp16 weights and activations, a fixed input size, and image input and output (RGB 0–255), saved as `Models/<model>-<W>x<H>.mlpackage`;
   - downsamples real photos (the sample pictures in `/Library/User Pictures`), upscales them with PyTorch and with Core ML, and writes PSNR figures to `Models/conversion-report.json`.

The app's "Compile Core ML models" build phase compiles every `Models/*.mlpackage` into the app bundle. You can also drop `.mlpackage` or `.mlmodelc` files into `~/Library/Application Support/MosaicoCam/Models` and press **Rescan models**. Any model works if it has an RGB image input named `input` and an image output named `output`, and is named `<family>-<W>x<H>`.

Options:

```bash
scripts/convert_models.sh --models spanv2-x4 --sizes 640x360 800x450
scripts/convert_models.sh --models realesrgan-x4v3 --denoise 0.3   # 0 = strongest denoise, 1 = sharpest
```

## Benchmark tool

`mosaico-bench` runs the app's `FrameProcessor` synchronously on still frames for every engine, camera size and compute unit. It needs no camera.

```bash
xcodegen generate
xcodebuild -project MosaicoCam.xcodeproj -scheme mosaico-bench -configuration Release -derivedDataPath build/DerivedData build
build/DerivedData/Build/Products/Release/mosaico-bench --models Models --json bench-output/results.json --save bench-output/frames
build/DerivedData/Build/Products/Release/mosaico-bench --models Models --only SPANV2 --camera 640x480 --blur
build/DerivedData/Build/Products/Release/mosaico-bench --test-pattern --camera 1280x720 --save bench-output/pattern
build/DerivedData/Build/Products/Release/mosaico-bench --image portrait.jpg --enhance --background studio --only "RT4KSR x3 1280x720 [gpu]"
build/DerivedData/Build/Products/Release/mosaico-bench --frame-gen --frame-gen-live 17 --only none
```

`--enhance` turns on follow face, face light, soft skin, auto exposure and white balance, and glow. `--set faceLight=0.8` sets one option. `--fake-face` times the face effects on pictures without people.

## Project layout

| Path | Contents |
|---|---|
| `App/Capture` | AVFoundation capture (`CameraCapture`), ESP-Mosaico detection, test pattern |
| `App/Processing` | Settings, Core Image graph (`FilterPipeline`), Vision segmentation and face detection, auto framing and auto light (`FaceEnhancements`), frame generation (`FrameGenerator`), `FrameProcessor` (newest-frame-wins pipeline and stats) |
| `App/Upscale` | `Upscaler` protocol, Lanczos, MetalFX, VideoToolbox ML scalers, Core ML engine and model catalogue |
| `App/Output` | `VirtualCameraSink` (CoreMediaIO sink stream client), `ExtensionManager` (`OSSystemExtensionRequest`) |
| `App/UI` | SwiftUI window, controls and `AVSampleBufferDisplayLayer` preview |
| `App/Audio` | Microphone: device lookup (`AudioDevices`), capture → filters → virtual microphone (`AudioPipeline`), the filter chain (`VoiceFilters`), the DeepFilterNet wrapper, the driver installer, and Xiph's RNNoise (C, BSD-3-Clause) |
| `AudioDriver` | The "MosaicoCam Microphone" Core Audio server plug-in |
| `CameraExtension` | The CMIO camera extension: source and sink streams, format scaling, placeholder card |
| `Shared` | IDs and formats shared by the app and the extension |
| `Bench` | `mosaico-bench` |
| `Config` | Signing settings; your own values go in the git-ignored `Local.xcconfig` |
| `scripts` | Model conversion and install |

## Troubleshooting

- **Extension status / versions:** `systemextensionsctl list` (look under `com.apple.system_extension.cmio`).
- **Extension logs:**

  ```bash
  /usr/bin/log stream --predicate 'subsystem ENDSWITH ".mosaicocam.camera-extension"'
  ```

- **App logs:**

  ```bash
  /usr/bin/log stream --predicate 'subsystem ENDSWITH ".mosaicocam"'
  ```

- **USB camera (host side):**

  ```bash
  /usr/bin/log show --last 5m --predicate 'process == "UVCAssistant"'
  ```

- **"Move MosaicoCam.app to /Applications":** activation is refused from DerivedData. Run `scripts/install.sh`.
- **The old extension keeps running after a rebuild:** the build number didn't change. Use `install.sh`, or pass `CURRENT_PROJECT_VERSION=<higher>` to `xcodebuild`.
- **Removing it:** press **Remove** in the app (or delete the app from /Applications), then confirm in System Settings.
- **Photo Booth shows the "open the app" card:** the app isn't running, or it isn't connected to the sink. The status at the bottom right of the app window says "Sending to MosaicoCam camera" when it is.
- **"MosaicoCam" is missing from an app's camera list, or the app says "Waiting for the MosaicoCam camera…":** restart that app. Apps only see camera extensions that were active when they started.
- **"MosaicoCam Microphone" is missing:** press **Install microphone…** in the app (or run `scripts/install_audio_driver.sh`); call apps that were open may need a restart to list it.
- **The microphone is silent:** MosaicoCam must be running, and its Microphone section must show a source. The meters show what it hears and sends; "Test without an app" runs it without a call.
- **Low frame rate with the ESP-Mosaico board:** compare the overlay's "camera fps" with the output fps. If both are low, the camera is the limit (dim light lengthens exposure). `UVCAssistant` logs show corrupt MJPEG frames coming from the board.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md).

## Licence

MosaicoCam is released under the [MIT License](LICENSE).

The microphone's engines: RNNoise is included (BSD-3-Clause); DeepFilterNet 3 (MIT or Apache-2.0) is built by `scripts/build_deepfilternet.sh` and not committed. Their licences are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

The super-resolution models are not part of this repository. `scripts/convert_models.sh` downloads them from their authors; their code licences, and the research-only terms of their training data, are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

MosaicoCam is an independent project, not affiliated with or endorsed by Apple or Espressif. Apple, macOS, FaceTime and Photo Booth are trademarks of Apple Inc.; other names belong to their owners.
