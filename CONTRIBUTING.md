# Contributing to MosaicoCam

Bug reports, measurements on other Macs and pull requests are welcome.

## Setting up

1. Install Xcode 26 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).
2. `cp Config/Local.xcconfig.example Config/Local.xcconfig` and set your Apple developer team ID and a bundle ID prefix you own. The camera extension can't be signed without a team; see [README → Signing](README.md#signing).
3. `xcodegen generate` creates `MosaicoCam.xcodeproj`. It isn't committed, so run XcodeGen again after editing `project.yml` or adding files.
4. `scripts/install.sh` builds, installs to /Applications and opens the app. The camera extension only activates from /Applications.
5. Optional: `scripts/convert_models.sh` downloads and converts the neural super-resolution models. Without them, the app still runs with MetalFX and Apple's built-in scalers.

## Pull requests

- Keep each pull request to one change, and say how you tested it: which Mac and macOS version, and which camera, the test pattern, or `mosaico-bench`.
- For changes in the frame path, include `mosaico-bench` timings from before and after on the same Mac. The pipeline has to keep a 25 fps camera at 4K output in real time.
- The project should build without warnings.
- Don't commit model weights, converted models, benchmark frames or photos of people. They are git-ignored for that reason.
- Changes to `CameraExtension/` or `Shared/` replace the installed system extension on the next install. Apps that are using the camera then lose MosaicoCam until they are restarted.

## Reporting a bug

Please include:

- your Mac model, macOS version and camera
- the preview overlay's line (engine, fps, stage times)
- for camera-extension problems: `systemextensionsctl list` and the log commands from [README → Troubleshooting](README.md#troubleshooting)

## Security issues

Please report vulnerabilities privately through the repository's **Security → Report a vulnerability** page rather than in a public issue.

## Licence

By contributing, you agree that your contribution is licensed under the [MIT License](LICENSE).
