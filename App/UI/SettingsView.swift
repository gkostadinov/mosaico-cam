import SwiftUI

/// MosaicoCam → Settings… (⌘,): devices, drivers and the engine details most people never touch.
struct SettingsView: View {
    @Bindable var model: AppModel

    var body: some View {
        TabView {
            GeneralSettings(model: model)
                .tabItem { Label("General", systemImage: "gearshape") }
            DriverSettings(model: model)
                .tabItem { Label("Camera & Microphone", systemImage: "video.badge.waveform") }
            AdvancedSettings(model: model)
                .tabItem { Label("Advanced", systemImage: "cpu") }
        }
        .frame(width: 560)
        .formStyle(.grouped)
    }
}

private struct GeneralSettings: View {
    @Bindable var model: AppModel
    @AppStorage(UIKeys.showPerformance) private var showPerformance = false
    @AppStorage(UIKeys.setupDone) private var setupDone = false

    var body: some View {
        Form {
            Section("ESP-Mosaico") {
                Toggle("Switch to the board's camera when it appears", isOn: $model.preferMosaico)
                Toggle("Switch to the board's microphone when it appears", isOn: $model.preferMosaicoMic)
            }
            Section("Window") {
                Toggle("Show performance over the picture", isOn: $showPerformance)
                Button("Show the Welcome Checklist Again") { setupDone = false }
                    .help("Shown the next time the window opens")
            }
            Section("Snapshots") {
                LabeledContent("Saved to", value: "~/Pictures/MosaicoCam")
                Button("Show in Finder") {
                    let folder = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0].appendingPathComponent("MosaicoCam")
                    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([folder])
                }
            }
        }
        .frame(height: 340)
    }
}

private struct DriverSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            Section {
                LabeledContent("Status", value: model.extensionManager.status.text)
                LabeledContent("In this app", value: "build \(model.extensionManager.bundledVersion)")
                HStack {
                    Button("Install or Update") { model.extensionManager.install() }
                    Button("Remove") { model.extensionManager.uninstallAndStopAutoInstall() }
                    Spacer()
                    Button {
                        model.extensionManager.refresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Check again")
                }
            } header: {
                Text("Virtual camera “\(VirtualCameraConfig.deviceName)”")
            } footer: {
                Text("A camera extension. macOS asks you to allow it once, in System Settings → General → Login Items & Extensions. Apps that were open need a restart to see it.")
            }

            Section {
                LabeledContent("Status", value: model.virtualMicInstalled
                               ? "Installed (version \(model.installedMicDriverVersion ?? "?"))" : "Not installed")
                LabeledContent("In this app", value: VirtualMicInstaller.bundledVersion.map { "version \($0)" } ?? "not included in this build")
                HStack {
                    Button(model.virtualMicInstalled ? "Reinstall…" : "Install…") { model.installVirtualMic() }
                        .disabled(model.micInstalling || VirtualMicInstaller.bundledURL == nil)
                    Button("Remove…") { model.installVirtualMic(remove: true) }
                        .disabled(model.micInstalling || !model.virtualMicInstalled)
                    if model.micInstalling { ProgressView().controlSize(.small) }
                }
                if let message = model.micInstallMessage {
                    Text(message).font(.caption).foregroundStyle(.orange)
                }
            } header: {
                Text("Virtual microphone “\(VirtualMicConfig.micName)”")
            } footer: {
                Text("A Core Audio driver in /Library/Audio/Plug-Ins/HAL. Installing asks for an administrator's password and pauses all sound for a second.")
            }
        }
        .frame(height: 400)
    }
}

private struct AdvancedSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            Section("Super-resolution") {
                Picker("Engine", selection: $model.upscale.engine) {
                    ForEach(UpscaleEngineKind.allCases) { Text($0.title).tag($0) }
                }
                if model.upscale.engine == .coreML {
                    Picker("Run on", selection: $model.upscale.computeUnits) {
                        ForEach(ComputeUnitsChoice.allCases) { Text($0.title).tag($0) }
                    }
                    Toggle("Match model size to camera", isOn: $model.upscale.matchModelToCamera)
                }
                LabeledContent("Models found", value: "\(model.models.count)")
                Button("Look for Models Again") { model.reloadModels() }
            }
            Section {
                LabeledContent("Noise removal", value: DeepFilterNet.isAvailable ? "DeepFilterNet 3 and RNNoise" : "RNNoise (DeepFilterNet not built in)")
            } header: {
                Text("Voice")
            } footer: {
                if !DeepFilterNet.isAvailable {
                    Text("Run scripts/build_deepfilternet.sh and rebuild to add DeepFilterNet 3.")
                }
            }
        }
        .frame(height: 340)
    }
}
