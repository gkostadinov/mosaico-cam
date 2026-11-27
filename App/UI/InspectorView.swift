import SwiftUI

/// The controls, in four tabs: the picture's look, the enhancements, the voice, and what goes out.
struct InspectorView: View {
    static let width: CGFloat = 380
    @Bindable var model: AppModel
    @AppStorage(UIKeys.inspectorTab) private var tab: InspectorTab = .picture

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ForEach(InspectorTab.allCases) { item in
                    Button {
                        withAnimation(.snappy(duration: 0.2)) { tab = item }
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: item.symbol).font(.system(size: 15, weight: .medium))
                            Text(item.title).font(.caption2.weight(.medium))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .foregroundStyle(tab == item ? Color.accentColor : .secondary)
                        .background(tab == item ? Color.accentColor.opacity(0.14) : .clear,
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(item.title)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            Divider()
            Group {
                switch tab {
                case .picture: PictureTab(model: model)
                case .enhance: EnhanceTab(model: model)
                case .voice: VoiceTab(model: model)
                case .output: OutputTab(model: model)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - Picture

private struct PictureTab: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            Section {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 10) {
                    ForEach(LookPreset.allCases) { preset in
                        LookSwatch(preset: preset, selected: model.settings.look == preset)
                            .onTapGesture { withAnimation(.snappy) { model.settings.look = preset } }
                    }
                }
                .padding(.vertical, 4)
                if model.settings.look != .none {
                    LabeledSlider("Intensity", symbol: "dial.medium", value: $model.settings.lookIntensity, range: 0...1)
                }
            } header: {
                Text("Look")
            }

            Section {
                LabeledSlider("Exposure", symbol: "plusminus.circle", value: $model.settings.exposure, range: -2...2, neutral: 0)
                LabeledSlider("Brightness", symbol: "sun.max", value: $model.settings.brightness, range: -0.3...0.3, neutral: 0)
                LabeledSlider("Contrast", symbol: "circle.lefthalf.filled", value: $model.settings.contrast, range: 0.5...1.5, neutral: 1)
                LabeledSlider("Saturation", symbol: "drop", value: $model.settings.saturation, range: 0...2, neutral: 1)
                LabeledSlider("Vibrance", symbol: "sparkles", value: $model.settings.vibrance, range: -1...1, neutral: 0)
                LabeledSlider("Warmth", symbol: "thermometer.medium", value: $model.settings.warmth, range: -1...1, neutral: 0)
                LabeledSlider("Tint", symbol: "paintpalette", value: $model.settings.tint, range: -1...1, neutral: 0)
            } header: {
                HStack {
                    Text("Light and colour")
                    Spacer()
                    Button("Reset All") { withAnimation(.snappy) { model.resetFilters() } }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }

            Section("Detail and style") {
                LabeledSlider("Sharpen", symbol: "triangle", value: $model.settings.sharpen, range: 0...1)
                LabeledSlider("Denoise", symbol: "aqi.low", value: $model.settings.denoise, range: 0...1)
                    .help("Removes sensor noise across frames (Apple's temporal noise filter), keeping skin and hair texture")
                LabeledSlider("Glow", symbol: "light.max", value: $model.settings.glow, range: 0...1)
                LabeledSlider("Vignette", symbol: "circle.dashed", value: $model.settings.vignette, range: 0...1)
            }
        }
    }
}

// MARK: - Enhance

private struct EnhanceTab: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $model.settings.followFace) {
                    Label("Follow face", systemImage: "viewfinder")
                }
                .help("Pans and zooms to keep you in frame; super-resolution keeps the zoomed picture sharp")
                if model.settings.followFace {
                    LabeledSlider("Framing", value: $model.settings.followFaceFraming, range: 0...1, neutral: 0.5)
                        .help("0 = wide (upper body), 1 = tight (head)")
                    LabeledSlider("Speed", value: $model.settings.followFaceSpeed, range: 0...1, neutral: 0.5)
                        .help("0 = slow and smooth, 1 = fast")
                } else {
                    LabeledSlider("Zoom", symbol: "plus.magnifyingglass", value: $model.settings.zoom, range: 1...3, neutral: 1, format: "%.2f×")
                }
                Picker(selection: $model.settings.framing) {
                    ForEach(FilterSettings.Framing.allCases) { Text($0.title).tag($0) }
                } label: {
                    Label("Fit", systemImage: "aspectratio")
                }
                .pickerStyle(.segmented)
                Picker(selection: $model.settings.rotation) {
                    ForEach(FilterSettings.Rotation.allCases) { Text($0.title).tag($0) }
                } label: {
                    Label("Rotate", systemImage: "rotate.right")
                }
                .pickerStyle(.menu)
                Toggle(isOn: $model.settings.mirrorOutput) {
                    Label("Mirror what others see", systemImage: "arrow.left.and.right")
                }
                Toggle(isOn: $model.settings.mirrorPreview) {
                    Label("Mirror my preview", systemImage: "arrow.left.and.right.square")
                }
            } header: {
                Text("Framing")
            }

            Section {
                LabeledSlider("Face light", symbol: "light.recessed", value: $model.settings.faceLight, range: 0...1)
                LabeledSlider("Soft skin", symbol: "face.smiling", value: $model.settings.skinSmoothing, range: 0...1)
                Toggle(isOn: $model.settings.autoExposure) {
                    Label("Auto exposure", systemImage: "camera.metering.center.weighted")
                }
                .help("Keeps your face (or the scene) at a steady brightness")
                Toggle(isOn: $model.settings.autoWhiteBalance) {
                    Label("Auto white balance", systemImage: "circle.lefthalf.striped.horizontal")
                }
            } header: {
                Text("Face")
            } footer: {
                Text("On-device Vision face detection.")
            }

            Section("Background") {
                Picker(selection: $model.settings.background) {
                    ForEach(FilterSettings.BackgroundMode.allCases) { Text($0.title).tag($0) }
                } label: {
                    Label("Background", systemImage: "person.and.background.dotted")
                }
                .pickerStyle(.menu)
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
                        Text(model.settings.backgroundImagePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "No picture")
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Choose…") { model.chooseBackgroundImage() }
                    }
                case .none, .studio:
                    EmptyView()
                }
            }

            Section {
                Toggle(isOn: $model.upscale.frameGeneration) {
                    Label("Smooth to 25 fps", systemImage: "film.stack")
                }
            } header: {
                Text("Motion")
            } footer: {
                Text("Apple's ML frame interpolation fills in frames when the camera is slower than 25 fps. Adds about one camera frame of delay.")
            }
        }
    }
}

// MARK: - Voice

private struct VoiceTab: View {
    @Bindable var model: AppModel

    private var running: Bool { if case .running = model.micState { true } else { false } }

    var body: some View {
        Form {
            Section {
                Picker(selection: $model.selectedMicID) {
                    if model.mics.isEmpty { Text("No microphone").tag(String?.none) }
                    ForEach(model.mics) { mic in
                        Text(mic.isMosaico ? "★ \(mic.name)" : mic.name).tag(Optional(mic.id))
                    }
                } label: {
                    Label("Microphone", systemImage: "mic")
                }
                if running {
                    MicMeters(model: model)
                }
                Toggle(isOn: $model.micTest) {
                    Label("Listen now to set it up", systemImage: "ear")
                }
                .help("Runs the microphone and filters without a call app, to watch the meters")
                Toggle(isOn: $model.micMuted) {
                    Label("Mute", systemImage: "mic.slash")
                }
                StatusDot(tone: micTone, text: model.micStatusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                MicNote(model: model)
                if !model.virtualMicInstalled || model.micDriverUpdateAvailable {
                    HStack {
                        Button(model.virtualMicInstalled ? "Update the Virtual Microphone…" : "Install the Virtual Microphone…") {
                            model.installVirtualMic()
                        }
                        .disabled(model.micInstalling || VirtualMicInstaller.bundledURL == nil)
                        if model.micInstalling { ProgressView().controlSize(.small) }
                    }
                }
                if let message = model.micInstallMessage {
                    Text(message).font(.caption).foregroundStyle(.orange)
                }
            } header: {
                Text("Microphone")
            }

            Section {
                Picker(selection: $model.voice.suppression) {
                    ForEach(VoiceSettings.Suppression.allCases) { Text($0.title).tag($0) }
                } label: {
                    Label("Engine", systemImage: "brain")
                }
                if model.voice.suppression != .off {
                    LabeledSlider("Strength", symbol: "dial.high", value: $model.voice.suppressionStrength, range: 0...1, neutral: 0.85)
                        .help("How far background noise may be turned down; lower keeps more room sound")
                }
            } header: {
                Text("Noise removal")
            } footer: {
                Text(model.voice.suppression == .deepFilterNet
                     ? "DeepFilterNet 3: a full-band neural speech enhancer, on this Mac. Adds about 30 ms."
                     : "RNNoise: a small neural suppressor; light on the CPU. Adds about 10 ms.")
            }

            Section("Level") {
                Toggle(isOn: $model.voice.autoLevel) {
                    Label("Auto level", systemImage: "slider.vertical.3")
                }
                .help("A steady voice level, near or far from the mic, without boosting the room between sentences")
                if model.voice.autoLevel {
                    LabeledSlider("Target", value: $model.voice.targetLevel, range: -30 ... -12, neutral: -20, format: "%.0f dB")
                    LabeledSlider("Max boost", value: $model.voice.maxBoost, range: 0...36, neutral: 24, format: "%.0f dB")
                } else {
                    LabeledSlider("Gain", value: $model.voice.manualGain, range: -12...24, neutral: 0, format: "%+.0f dB")
                }
            }

            Section {
                LabeledSlider("Clarity", symbol: "waveform.badge.plus", value: $model.voice.clarity, range: 0...1, neutral: 0.3)
                    .help("A gentle presence lift around 3.5 kHz")
                Toggle(isOn: $model.voice.lowCut) {
                    Label("Low cut", systemImage: "waveform.path.badge.minus")
                }
                .help("80 Hz: rumble, desk knocks, wind")
                Picker(selection: $model.voice.hum) {
                    ForEach(VoiceSettings.Hum.allCases) { Text($0.title).tag($0) }
                } label: {
                    Label("Hum", systemImage: "bolt")
                }
                .pickerStyle(.segmented)
                Toggle(isOn: $model.voice.gate) {
                    Label("Quiet between sentences", systemImage: "pause.circle")
                }
                .help("Turns the room down a further 18 dB while you're not speaking")
            } header: {
                HStack {
                    Text("Clean-up")
                    Spacer()
                    Button("Reset All") { withAnimation(.snappy) { model.resetVoice() } }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
        }
    }

    private var micTone: StatusDot.Tone {
        if !model.virtualMicInstalled { return .problem }
        switch model.micState {
        case .running: return .good
        case .starting: return .waiting
        case .failed: return .problem
        case .stopped: return .off
        }
    }
}

/// The live meters: their own view, so 10 updates a second redraw only these rows.
private struct MicMeters: View {
    let model: AppModel

    var body: some View {
        let m = model.voiceMeters
        LevelMeter(title: "Mic", symbol: "mic", level: m.input)
        LevelMeter(title: "To apps", symbol: "waveform", level: model.micMuted ? -120 : m.output)
        HStack(spacing: 14) {
            Label(String(format: "%.0f%%", m.speech * 100), systemImage: "person.wave.2")
                .help("Voice activity")
            Label(String(format: "%+.1f dB", m.gain), systemImage: "slider.vertical.3")
                .help("Auto level's gain")
            Label(String(format: "−%.0f dB", m.reduction), systemImage: "speaker.slash")
                .help("Noise removed between sentences")
            Spacer()
            Text(String(format: "%.2f ms", m.processMs))
                .help("Filter time per 10 ms of audio")
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
    }
}

private struct MicNote: View {
    let model: AppModel

    var body: some View {
        if let note = model.voiceMeters.note {
            Text(note).font(.caption).foregroundStyle(.orange)
        }
    }
}

// MARK: - Output

private struct OutputTab: View {
    @Bindable var model: AppModel
    @AppStorage(UIKeys.showPerformance) private var showPerformance = false

    var body: some View {
        Form {
            Section {
                StatusDot(tone: cameraTone, text: cameraText)
                if !model.extensionManager.isInApplicationsFolder {
                    Text("Running from \(Bundle.main.bundleURL.deletingLastPathComponent().path). Move MosaicoCam to Applications to install the camera.")
                        .font(.caption).foregroundStyle(.orange)
                }
                Picker(selection: $model.upscale.outputHeight) {
                    ForEach(UpscaleSettings.outputHeights, id: \.self) { height in
                        Text(verbatim: height == 2160 ? "4K (3840×2160)" : "\(String(height * 16 / 9))×\(String(height))").tag(height)
                    }
                } label: {
                    Label("Resolution", systemImage: "rectangle.on.rectangle")
                }
            } header: {
                Text("Camera “\(VirtualCameraConfig.deviceName)”")
            } footer: {
                Text("Choose “\(VirtualCameraConfig.deviceName)” as the camera in FaceTime, Zoom, Photo Booth or your browser.")
            }

            Section {
                StatusDot(tone: model.virtualMicInstalled ? (model.virtualMicInUse ? .good : .off) : .problem,
                          text: model.virtualMicInstalled
                            ? (model.virtualMicInUse ? "In use by an app" : "Installed, waiting for an app")
                            : "Not installed")
            } header: {
                Text("Microphone “\(VirtualMicConfig.micName)”")
            } footer: {
                Text("Choose “\(VirtualMicConfig.micName)” as the microphone in your call app.")
            }

            Section {
                Picker(selection: $model.upscale.engine) {
                    ForEach(UpscaleEngineKind.allCases) { Text($0.title).tag($0) }
                } label: {
                    Label("Engine", systemImage: "cpu")
                }
                switch model.upscale.engine {
                case .appleLowLatency:
                    Picker("Factor", selection: $model.upscale.lowLatencyFactor) {
                        Text("1.5× from 1280×720").tag(Float(1.5))
                        Text("2× from 960×540").tag(Float(2))
                        Text("4× from 480×270").tag(Float(4))
                    }
                case .appleSuperResolution:
                    Picker("Source", selection: $model.upscale.appleSRInputHeight) {
                        Text("960×540 → exact 4K").tag(540)
                        Text("1280×720 → 5K, then down").tag(720)
                    }
                    HStack {
                        Text(model.appleModelStatus).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if model.appleModelStatus != "Model ready" {
                            Button("Download Model") { model.downloadAppleModel() }
                                .disabled(model.appleModelDownloading)
                        }
                    }
                case .coreML:
                    if model.models.isEmpty {
                        Text("No Core ML models yet: run scripts/convert_models.sh and rebuild, or put .mlpackage files in ~/Library/Application Support/MosaicoCam/Models.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Picker("Model", selection: $model.upscale.modelPath) {
                            ForEach(model.models) { entry in
                                Text(verbatim: "\(entry.name) · \(String(Int(entry.inputSize.width)))×\(String(Int(entry.inputSize.height)))").tag(Optional(entry.url.path))
                            }
                        }
                        Toggle("Match model size to camera", isOn: $model.upscale.matchModelToCamera)
                            .help("Uses the largest input size the camera fills and steps down if it can't keep up")
                    }
                default:
                    EmptyView()
                }
                Toggle(isOn: $showPerformance) {
                    Label("Show performance", systemImage: "gauge.with.dots.needle.67percent")
                }
            } header: {
                Text("Super-resolution")
            } footer: {
                Text("Larger inputs keep more detail and cost more time per frame. More engine options are in Settings.")
            }
        }
    }

    private var cameraTone: StatusDot.Tone {
        switch model.extensionManager.status {
        case .active: model.sinkState == .connected ? .good : .waiting
        case .installing, .unknown: .waiting
        case .needsApproval, .needsReboot, .failed, .notInstalled, .removed: .problem
        }
    }

    private var cameraText: String {
        if case .active = model.extensionManager.status {
            return model.sinkState == .connected ? "Sending the picture" : "Waiting for the camera to connect…"
        }
        return model.extensionManager.status.text
    }
}
