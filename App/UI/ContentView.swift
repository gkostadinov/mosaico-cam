import SwiftUI

/// The main window: the picture on a dark stage, sources and status in the toolbar,
/// controls in the inspector.
struct ContentView: View {
    @Bindable var model: AppModel
    @AppStorage(UIKeys.showInspector) private var showInspector = true
    @AppStorage(UIKeys.showPerformance) private var showPerformance = false
    @AppStorage(UIKeys.setupDone) private var setupDone = false
    @State private var showSetup = false
    @State private var showChecklist = false

    var body: some View {
        StageView(model: model, showPerformance: showPerformance)
            .toolbar {
                ToolbarItemGroup(placement: .principal) {
                    CameraMenu(model: model)
                    MicMenu(model: model)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    SetupButton(model: model, isPresented: $showChecklist)
                    Button {
                        withAnimation(.snappy) { showInspector.toggle() }
                    } label: {
                        Label("Inspector", systemImage: "sidebar.right")
                    }
                    .help("Show or hide the controls (⌥⌘I)")
                }
            }
            .inspector(isPresented: $showInspector) {
                InspectorView(model: model)
                    // One width for every tab: with a range, the column followed each tab's
                    // ideal width and jumped when switching tabs.
                    .inspectorColumnWidth(InspectorView.width)
            }
            .sheet(isPresented: $showSetup) {
                SetupSheet(model: model) {
                    setupDone = true
                    showSetup = false
                }
            }
            .onAppear {
                if !setupDone { showSetup = true }
            }
            .frame(minWidth: 980, minHeight: 620)
    }
}

// MARK: - Stage

private struct StageView: View {
    @Bindable var model: AppModel
    let showPerformance: Bool
    @State private var flash = false

    private var live: Bool { model.stats.outputFPS > 0 }

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.11), Color(white: 0.06)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            PreviewView(renderer: model.preview, cornerRadius: 14)
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    if !live {
                        EmptyStage(model: model)
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(.white)
                        .opacity(flash ? 0.65 : 0)
                        .allowsHitTesting(false)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(.white.opacity(0.07), lineWidth: 1)
                }
                .overlay(alignment: .topLeading) {
                    if live { StageBadges(model: model).padding(12) }
                }
                .overlay(alignment: .topTrailing) {
                    if live && showPerformance { PerformanceOverlay(stats: model.stats, compare: model.compare).padding(12) }
                }
                .overlay(alignment: .bottom) {
                    StageControls(model: model) {
                        model.saveSnapshot()
                        withAnimation(.easeOut(duration: 0.05)) { flash = true }
                        withAnimation(.easeIn(duration: 0.45).delay(0.06)) { flash = false }
                    }
                    .padding(.bottom, 14)
                    .opacity(live ? 1 : 0)
                }
                .shadow(color: .black.opacity(0.5), radius: 24, y: 10)
                .padding(24)
        }
        .environment(\.colorScheme, .dark)
    }
}

/// Shown on the stage while no picture comes through.
private struct EmptyStage: View {
    @Bindable var model: AppModel

    private var noCamera: Bool { !model.devices.contains { $0.id != TestPatternSource.deviceID } }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(white: 0.09))
            VStack(spacing: 14) {
                ZStack {
                    Circle().fill(.white.opacity(0.06)).frame(width: 84, height: 84)
                    Image(systemName: noCamera ? "web.camera" : "camera.aperture")
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(.white.opacity(0.85))
                        .symbolEffect(.pulse, isActive: !noCamera)
                }
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    // Opened a while ago but no picture: a closed laptop lid, or a camera another app holds.
                    let silent = model.cameraOpenedAt.map { context.date.timeIntervalSince($0) > 4 } ?? false
                    VStack(spacing: 14) {
                        Text(noCamera ? "Connect your ESP-Mosaico" : (silent ? "No picture from the camera" : "Starting the camera…"))
                            .font(.title2.weight(.semibold))
                        Text(noCamera
                             ? "On the board, open Tools → Webcam and tap the camera. MosaicoCam switches to it as soon as it appears."
                             : (silent
                                ? "\(model.cameraStatus). It is open but sends nothing: if it is the Mac's built-in camera, is the lid closed? Pick another camera in the toolbar."
                                : model.cameraStatus))
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: 440)
                    }
                }
                if noCamera {
                    HStack(spacing: 10) {
                        Button("Use the Test Pattern") { model.selectedDeviceID = TestPatternSource.deviceID }
                        Button("Look Again") { model.refreshDevices() }
                    }
                    .controlSize(.large)
                    .padding(.top, 4)
                }
            }
            .padding(32)
        }
    }
}

/// Top-left: what goes out, and the microphone.
private struct StageBadges: View {
    @Bindable var model: AppModel

    private var resolution: String {
        switch Int(model.stats.outputSize.height) {
        case 2160: "4K"
        case 1440: "1440p"
        case 1080: "1080p"
        case 720: "720p"
        case let h: "\(h)p"
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(model.stats.outputFPS >= 24 ? .green : (model.stats.outputFPS >= 15 ? .yellow : .orange))
                    .frame(width: 7, height: 7)
                Text("\(resolution) · \(Int(model.stats.outputFPS.rounded())) fps")
                    .font(.callout.monospacedDigit().weight(.medium))
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .glassEffect(.regular, in: .capsule)
            if case .running = model.micState {
                HStack(spacing: 6) {
                    Image(systemName: model.micMuted ? "mic.slash.fill" : "mic.fill")
                        .foregroundStyle(model.micMuted ? .red : .primary)
                    LevelBar(level: model.micMuted ? -120 : model.voiceMeters.output, height: 5)
                        .frame(width: 56)
                }
                .font(.callout)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .glassEffect(.regular, in: .capsule)
                .help(model.virtualMicInUse ? "MosaicoCam Microphone is in use" : "Testing the microphone")
            }
        }
    }
}

/// The floating bar under the picture: the things you reach for during a call.
private struct StageControls: View {
    @Bindable var model: AppModel
    let snapshot: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            StageButton(symbol: "viewfinder", help: "Follow face", active: model.settings.followFace) {
                model.settings.followFace.toggle()
            }
            Menu {
                Picker("Background", selection: $model.settings.background) {
                    ForEach(FilterSettings.BackgroundMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Image(systemName: "person.and.background.dotted")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 34, height: 34)
                    .foregroundStyle(model.settings.background != .none ? Color.accentColor : .primary)
                    .background(model.settings.background != .none ? Color.accentColor.opacity(0.18) : .clear, in: Circle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Background")
            StageButton(symbol: "minus.magnifyingglass", help: "Zoom out") {
                model.settings.zoom = max(1, (model.settings.zoom - 0.25).rounded(toPlaces: 2))
            }
            .disabled(model.settings.followFace || model.settings.zoom <= 1)
            Text(String(format: "%.2g×", model.settings.zoom))
                .font(.callout.monospacedDigit())
                .frame(width: 38)
                .foregroundStyle(.secondary)
            StageButton(symbol: "plus.magnifyingglass", help: "Zoom in") {
                model.settings.zoom = min(3, model.settings.zoom + 0.25)
            }
            .disabled(model.settings.followFace || model.settings.zoom >= 3)
            Divider().frame(height: 20).padding(.horizontal, 4)
            StageButton(symbol: "rectangle.split.2x1", help: "Compare: plain resize on the left (⌘K)", active: model.compare) {
                model.compare.toggle()
            }
            StageButton(symbol: model.micMuted ? "mic.slash.fill" : "mic.fill",
                        help: model.micMuted ? "Unmute the microphone (⇧⌘A)" : "Mute the microphone (⇧⌘A)",
                        active: model.micMuted) {
                model.micMuted.toggle()
            }
            StageButton(symbol: "camera.shutter.button", help: "Snapshot to ~/Pictures/MosaicoCam (⌘S)", action: snapshot)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .glassEffect(.regular, in: .capsule)
    }
}

/// Timings per stage, for tuning (View → Show Performance).
private struct PerformanceOverlay: View {
    let stats: ProcessingStats
    let compare: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(String(format: "out %.1f fps · camera %.1f fps", stats.outputFPS, stats.cameraFPS))
                .fontWeight(.semibold)
            if stats.droppedFPS > 0.5 {
                Text(String(format: "skipped %.0f/s", stats.droppedFPS)).foregroundStyle(.orange)
            }
            Text(String(format: "SR %.1f · filters %.1f · post %.1f · total %.1f ms", stats.upscaleMs, stats.filterMs, stats.postMs, stats.totalMs))
            if stats.segmentMs > 0 || stats.faceMs > 0 {
                Text(String(format: "mask %.1f ms · faces %.1f ms (%d)", stats.segmentMs, stats.faceMs, stats.facesFound))
            }
            if let generation = stats.frameGeneration { Text(generation) }
            if stats.outputSize != .zero {
                Text("\(size(stats.cameraSize)) → \(size(stats.upscaleInputSize)) → \(size(stats.outputSize))")
            }
            if !stats.engineSummary.isEmpty { Text(stats.engineSummary) }
            if let error = stats.engineError {
                Text("⚠︎ \(error) (fallback engine)").foregroundStyle(.orange)
            }
            if compare { Text("◀ Lanczos | super-resolution ▶").foregroundStyle(.yellow) }
        }
        .font(.system(.caption, design: .monospaced))
        .padding(10)
        .glassEffect(.regular, in: .rect(cornerRadius: 10))
    }

    private func size(_ s: CGSize) -> String { "\(Int(s.width))×\(Int(s.height))" }
}

// MARK: - Toolbar

private struct CameraMenu: View {
    @Bindable var model: AppModel

    private var current: CameraDevice? { model.devices.first { $0.id == model.selectedDeviceID } }

    var body: some View {
        Menu {
            Picker("Camera", selection: $model.selectedDeviceID) {
                ForEach(model.devices) { device in
                    Label(device.name, systemImage: device.isMosaico ? "star.fill" : (device.id == TestPatternSource.deviceID ? "square.grid.3x3" : "web.camera"))
                        .tag(Optional(device.id))
                }
            }
            .pickerStyle(.inline)
            Divider()
            Toggle("Switch to ESP-Mosaico When It Appears", isOn: $model.preferMosaico)
        } label: {
            Label(current?.name ?? "No Camera", systemImage: "web.camera")
                .labelStyle(.titleAndIcon)
        }
        .help(model.cameraStatus)
        .fixedSize()
    }
}

private struct MicMenu: View {
    @Bindable var model: AppModel

    private var current: MicDevice? { model.mics.first { $0.id == model.selectedMicID } }

    var body: some View {
        Menu {
            Picker("Microphone", selection: $model.selectedMicID) {
                ForEach(model.mics) { mic in
                    Label(mic.name, systemImage: mic.isMosaico ? "star.fill" : "mic").tag(Optional(mic.id))
                }
            }
            .pickerStyle(.inline)
            Divider()
            Toggle("Switch to ESP-Mosaico When It Appears", isOn: $model.preferMosaicoMic)
            Toggle("Mute", isOn: $model.micMuted)
        } label: {
            HStack(spacing: 6) {
                Label(current?.name ?? "No Microphone", systemImage: model.micMuted ? "mic.slash" : "mic")
                    .labelStyle(.titleAndIcon)
                if case .running = model.micState {
                    MicMenuLevel(model: model)
                }
            }
        }
        .help(model.micStatusText)
        .fixedSize()
    }
}

/// The toolbar's little meter, in its own view so its updates don't rebuild the menu.
private struct MicMenuLevel: View {
    let model: AppModel

    var body: some View {
        LevelBar(level: model.micMuted ? -120 : model.voiceMeters.input, height: 4).frame(width: 36)
    }
}

private struct SetupButton: View {
    @Bindable var model: AppModel
    @Binding var isPresented: Bool

    var body: some View {
        let open = SetupChecklist.items(for: model).filter { !$0.done && $0.required }.count
        Button {
            isPresented.toggle()
        } label: {
            Label(open == 0 ? "Ready" : "Setup", systemImage: open == 0 ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(open == 0 ? .green : .orange)
        }
        .help(open == 0 ? "Camera and microphone are set up" : "\(open) setup step\(open == 1 ? "" : "s") left")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            SetupChecklistView(model: model)
                .padding(18)
                .frame(width: 400)
        }
    }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let p = pow(10, Double(places))
        return (self * p).rounded() / p
    }
}
