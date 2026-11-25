import SwiftUI

struct ControlsView: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            cameraSection
            superResolutionSection
            enhanceSection
            lookSection
            adjustSection
            backgroundSection
            frameSection
            virtualCameraSection
        }
        .formStyle(.grouped)
    }

    // MARK: Camera

    private var cameraSection: some View {
        Section("Camera") {
            Picker("Input", selection: $model.selectedDeviceID) {
                if model.devices.isEmpty {
                    Text("No camera").tag(String?.none)
                }
                ForEach(model.devices) { device in
                    Text(device.isMosaico ? "★ \(device.name)" : device.name).tag(Optional(device.id))
                }
            }
            Toggle("Switch to ESP-Mosaico when it appears", isOn: $model.preferMosaico)
            Text(model.cameraStatus)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Super-resolution

    private var superResolutionSection: some View {
        Section {
            Picker("Engine", selection: $model.upscale.engine) {
                ForEach(UpscaleEngineKind.allCases) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            Picker("Output", selection: $model.upscale.outputHeight) {
                ForEach(UpscaleSettings.outputHeights, id: \.self) { height in
                    Text(height == 2160 ? "3840×2160 (4K)" : "\(height * 16 / 9)×\(height)").tag(height)
                }
            }
            switch model.upscale.engine {
            case .appleLowLatency:
                Picker("ML factor", selection: $model.upscale.lowLatencyFactor) {
                    Text("1.5× from 1280×720").tag(Float(1.5))
                    Text("2× from 960×540").tag(Float(2))
                    Text("4× from 480×270").tag(Float(4))
                }
                Text("Apple's call-optimised model outputs up to 1920×1080 on this Mac; MetalFX finishes the step to the output size.")
                    .font(.caption).foregroundStyle(.secondary)
            case .appleSuperResolution:
                Picker("Source", selection: $model.upscale.appleSRInputHeight) {
                    Text("960×540 → exact 4K").tag(540)
                    Text("1280×720 → 5K, then downscale").tag(720)
                }
                HStack {
                    Text(model.appleModelStatus).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if model.appleModelStatus != "Model ready" {
                        Button("Download Apple model") { model.downloadAppleModel() }
                            .disabled(model.appleModelDownloading)
                    }
                }
            case .coreML:
                if model.models.isEmpty {
                    Text("No Core ML models found. Run scripts/convert_models.sh and rebuild, or put .mlpackage files in ~/Library/Application Support/MosaicoCam/Models.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Picker("Model", selection: $model.upscale.modelPath) {
                        ForEach(model.models) { entry in
                            Text("\(entry.name) · \(Int(entry.inputSize.width))×\(Int(entry.inputSize.height))").tag(Optional(entry.url.path))
                        }
                    }
                    Toggle("Match model size to camera", isOn: $model.upscale.matchModelToCamera)
                        .help("Uses the largest input size the camera fills and steps down if it can't keep up")
                    Picker("Run on", selection: $model.upscale.computeUnits) {
                        ForEach(ComputeUnitsChoice.allCases) { units in
                            Text(units.title).tag(units)
                        }
                    }
                }
                Button("Rescan models") { model.reloadModels() }
            default:
                EmptyView()
            }
            LabeledSlider("Sharpen", value: $model.settings.sharpen, range: 0...1)
        } header: {
            Text("Super-resolution")
        } footer: {
            Text("Higher input sizes keep more detail but cost more time per frame. The overlay shows the measured frame rate.")
        }
    }

    // MARK: Look

    private var lookSection: some View {
        Section("Look") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                ForEach(LookPreset.allCases) { preset in
                    Button {
                        model.settings.look = preset
                    } label: {
                        Text(preset.title)
                            .font(.callout)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(.bordered)
                    .tint(model.settings.look == preset ? .accentColor : nil)
                }
            }
            if model.settings.look != .none {
                LabeledSlider("Intensity", value: $model.settings.lookIntensity, range: 0...1)
            }
        }
    }

    // MARK: Adjust

    private var adjustSection: some View {
        Section {
            LabeledSlider("Exposure", value: $model.settings.exposure, range: -2...2, neutral: 0)
            LabeledSlider("Brightness", value: $model.settings.brightness, range: -0.3...0.3, neutral: 0)
            LabeledSlider("Contrast", value: $model.settings.contrast, range: 0.5...1.5, neutral: 1)
            LabeledSlider("Saturation", value: $model.settings.saturation, range: 0...2, neutral: 1)
            LabeledSlider("Vibrance", value: $model.settings.vibrance, range: -1...1, neutral: 0)
            LabeledSlider("Warmth", value: $model.settings.warmth, range: -1...1, neutral: 0)
            LabeledSlider("Tint", value: $model.settings.tint, range: -1...1, neutral: 0)
            LabeledSlider("Vignette", value: $model.settings.vignette, range: 0...1)
            LabeledSlider("Denoise", value: $model.settings.denoise, range: 0...1)
        } header: {
            HStack {
                Text("Adjust")
                Spacer()
                Button("Reset all") { model.resetFilters() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
    }

    // MARK: Background

    private var backgroundSection: some View {
        Section("Background") {
            Picker("Background", selection: $model.settings.background) {
                ForEach(FilterSettings.BackgroundMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            switch model.settings.background {
            case .blur, .dim:
                LabeledSlider("Strength", value: $model.settings.backgroundBlurStrength, range: 0...1)
            case .color:
                ColorPicker("Colour", selection: Binding(
                    get: {
                        let c = model.settings.backgroundColor
                        return Color(red: c.red, green: c.green, blue: c.blue)
                    },
                    set: { color in
                        if let rgb = NSColor(color).usingColorSpace(.sRGB) {
                            model.settings.backgroundColor = .init(red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent)
                        }
                    }
                ), supportsOpacity: false)
            case .image:
                HStack {
                    Text(model.settings.backgroundImagePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "No image")
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose…") { model.chooseBackgroundImage() }
                }
            case .none, .studio:
                EmptyView()
            }
        }
    }

    // MARK: Enhance

    private var enhanceSection: some View {
        Section {
            Toggle("Follow face", isOn: $model.settings.followFace)
                .help("Pans and zooms to keep you in frame. Super-resolution keeps the zoomed picture sharp.")
            if model.settings.followFace {
                LabeledSlider("Framing", value: $model.settings.followFaceFraming, range: 0...1, format: "%.2f")
                    .help("0 = wide (upper body), 1 = tight (head)")
                LabeledSlider("Speed", value: $model.settings.followFaceSpeed, range: 0...1, format: "%.2f")
                    .help("0 = slow and smooth, 1 = fast")
            }
            LabeledSlider("Face light", value: $model.settings.faceLight, range: 0...1)
            LabeledSlider("Soft skin", value: $model.settings.skinSmoothing, range: 0...1)
            Toggle("Auto exposure", isOn: $model.settings.autoExposure)
                .help("Keeps your face (or the scene) at a steady brightness")
            Toggle("Auto white balance", isOn: $model.settings.autoWhiteBalance)
            LabeledSlider("Glow", value: $model.settings.glow, range: 0...1)
                .help("Soft light / bloom")
            Toggle("Frame generation (to 25 fps)", isOn: $model.upscale.frameGeneration)
                .help("Interpolates extra frames with Apple's ML frame interpolation when the camera delivers fewer than 25 fps. Adds about one camera frame of delay.")
        } header: {
            Text("Enhance")
        } footer: {
            Text("Face features use on-device Vision face detection. Costs show in the preview overlay.")
        }
    }

    // MARK: Frame

    private var frameSection: some View {
        Section("Frame") {
            Picker("Framing", selection: $model.settings.framing) {
                ForEach(FilterSettings.Framing.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Picker("Rotate", selection: $model.settings.rotation) {
                ForEach(FilterSettings.Rotation.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            LabeledSlider("Zoom", value: $model.settings.zoom, range: 1...3, neutral: 1, format: "%.2f×")
                .disabled(model.settings.followFace)
            Toggle("Mirror output", isOn: $model.settings.mirrorOutput)
            Toggle("Mirror preview", isOn: $model.settings.mirrorPreview)
        }
    }

    // MARK: Virtual camera

    private var virtualCameraSection: some View {
        Section {
            Text(model.extensionManager.status.text)
                .font(.callout)
            if !model.extensionManager.isInApplicationsFolder {
                Text("Running from \(Bundle.main.bundleURL.deletingLastPathComponent().path). Copy MosaicoCam.app to /Applications to install the camera.")
                    .font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Button("Install / Update camera") { model.extensionManager.install() }
                Button("Remove") { model.extensionManager.uninstallAndStopAutoInstall() }
                Spacer()
                Button {
                    model.extensionManager.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh status")
            }
        } header: {
            Text("Virtual camera “\(VirtualCameraConfig.deviceName)”")
        } footer: {
            Text("Pick “\(VirtualCameraConfig.deviceName)” in FaceTime, Zoom, Photo Booth or your browser. Bundled extension build \(model.extensionManager.bundledVersion).")
        }
    }
}

/// A slider with its label and value, double-click the value to reset.
struct LabeledSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let neutral: Double
    let format: String

    init(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, neutral: Double? = nil, format: String = "%.2f") {
        self.title = title
        _value = value
        self.range = range
        self.neutral = neutral ?? range.lowerBound
        self.format = format
    }

    var body: some View {
        HStack {
            Text(title).frame(width: 78, alignment: .leading)
            Slider(value: $value, in: range)
            Text(String(format: format, value))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
                .onTapGesture(count: 2) { value = neutral }
                .help("Double-click to reset")
        }
    }
}
