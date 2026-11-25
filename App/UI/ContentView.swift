import SwiftUI

struct ContentView: View {
    @Bindable var model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ZStack(alignment: .topLeading) {
                    PreviewView(renderer: model.preview)
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black)
                    if model.stats.outputFPS == 0 {
                        Placeholder(status: model.cameraStatus)
                    }
                    StatsOverlay(stats: model.stats, compare: model.compare)
                        .padding(12)
                }
                .background(Color.black)
                BottomBar(model: model)
            }
            Divider()
            ControlsView(model: model)
                .frame(width: 360)
        }
        .frame(minWidth: 1000, minHeight: 620)
    }
}

private struct Placeholder: View {
    let status: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "web.camera")
                .font(.system(size: 44, weight: .light))
            Text(status)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .foregroundStyle(.white.opacity(0.75))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct StatsOverlay: View {
    let stats: ProcessingStats
    let compare: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                Label(String(format: "%.1f fps", stats.outputFPS), systemImage: "speedometer")
                    .foregroundStyle(stats.outputFPS >= 24 ? .green : (stats.outputFPS >= 15 ? .yellow : .orange))
                Text(String(format: "camera %.1f fps", stats.cameraFPS))
                if stats.droppedFPS > 0.5 {
                    Text(String(format: "skipped %.0f/s", stats.droppedFPS)).foregroundStyle(.orange)
                }
            }
            .font(.system(.callout, design: .monospaced).weight(.semibold))
            Text(String(format: "SR %.1f ms · filters %.1f ms · post %.1f ms · total %.1f ms", stats.upscaleMs, stats.filterMs, stats.postMs, stats.totalMs))
            if stats.segmentMs > 0 || stats.faceMs > 0 {
                Text(String(format: "in parallel: person mask %.1f ms · faces %.1f ms (%d found)", stats.segmentMs, stats.faceMs, stats.facesFound))
            }
            if let generation = stats.frameGeneration {
                Text(generation)
            }
            if stats.outputSize != .zero {
                Text("camera \(size(stats.cameraSize)) → SR input \(size(stats.upscaleInputSize)) → out \(size(stats.outputSize))")
            }
            if !stats.engineSummary.isEmpty {
                Text(stats.engineSummary)
            }
            if let error = stats.engineError {
                Text("⚠︎ \(error) (using a fallback engine)").foregroundStyle(.orange)
            }
            if compare {
                Text("◀ Lanczos | super-resolution ▶").foregroundStyle(.yellow)
            }
        }
        .font(.system(.caption, design: .monospaced))
        .foregroundStyle(.white)
        .padding(8)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
        .opacity(stats.outputFPS > 0 ? 1 : 0)
    }

    private func size(_ s: CGSize) -> String { "\(Int(s.width))×\(Int(s.height))" }
}

private struct BottomBar: View {
    @Bindable var model: AppModel

    var body: some View {
        HStack(spacing: 14) {
            Toggle(isOn: $model.compare) {
                Label("Compare", systemImage: "rectangle.split.2x1")
            }
            .toggleStyle(.button)
            .help("Left half: plain Lanczos upscale. Right half: super-resolution.")

            Button {
                model.saveSnapshot()
            } label: {
                Label("Snapshot", systemImage: "camera.shutter.button")
            }
            .help("Saves camera, filtered input, Lanczos reference and super-resolution PNGs to ~/Pictures/MosaicoCam")
            .keyboardShortcut("s", modifiers: [.command])

            if let snapshot = model.lastSnapshot {
                Button(snapshot.lastPathComponent) {
                    NSWorkspace.shared.activateFileViewerSelecting([snapshot])
                }
                .buttonStyle(.link)
            }
            Spacer()
            if model.relaunchSuggested {
                Button("Relaunch to connect") { model.relaunch() }
                    .help("macOS shows a newly installed or updated camera extension only to apps started after it. Restart other apps that use MosaicoCam too.")
            }
            VirtualCameraBadge(state: model.sinkState, extensionStatus: model.extensionManager.status)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.bar)
    }
}

private struct VirtualCameraBadge: View {
    let state: VirtualCameraSink.State
    let extensionStatus: ExtensionManager.Status

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text).font(.callout)
        }
    }

    private var color: Color {
        switch state {
        case .connected: .green
        case .searching: .secondary
        case .failed: .orange
        }
    }

    private var text: String {
        switch state {
        case .connected: "Sending to “\(VirtualCameraConfig.deviceName)” camera"
        case .searching:
            if case .active = extensionStatus { "Waiting for the MosaicoCam camera…" } else { "Virtual camera not installed" }
        case .failed(let message): message
        }
    }
}
