import SwiftUI

@main
struct MosaicoCamApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        Window("MosaicoCam", id: "main") {
            ContentView(model: model)
        }
        .defaultSize(width: 1440, height: 860)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands { MosaicoCamCommands(model: model) }

        Settings {
            SettingsView(model: model)
        }
    }
}

/// Menu commands and their shortcuts.
struct MosaicoCamCommands: Commands {
    @Bindable var model: AppModel
    @AppStorage(UIKeys.showInspector) private var showInspector = true
    @AppStorage(UIKeys.showPerformance) private var showPerformance = false
    @AppStorage(UIKeys.inspectorTab) private var tab: InspectorTab = .picture

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Take Snapshot") { model.saveSnapshot() }
                .keyboardShortcut("s", modifiers: .command)
            Button("Show Snapshots in Finder") {
                let folder = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0].appendingPathComponent("MosaicoCam")
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                NSWorkspace.shared.activateFileViewerSelecting([model.lastSnapshot ?? folder])
            }
        }
        CommandMenu("Camera") {
            Toggle("Follow Face", isOn: $model.settings.followFace)
                .keyboardShortcut("f", modifiers: [.command, .shift])
            Toggle("Mirror My Preview", isOn: $model.settings.mirrorPreview)
                .keyboardShortcut("m", modifiers: [.command, .shift])
            Toggle("Compare with Plain Resize", isOn: $model.compare)
                .keyboardShortcut("k", modifiers: .command)
            Divider()
            Toggle("Mute Microphone", isOn: $model.micMuted)
                .keyboardShortcut("a", modifiers: [.command, .shift])
            Divider()
            Button("Reset Picture") { model.resetFilters() }
            Button("Reset Voice") { model.resetVoice() }
        }
        CommandGroup(after: .sidebar) {
            Toggle("Show Inspector", isOn: $showInspector)
                .keyboardShortcut("i", modifiers: [.command, .option])
            Picker("Inspector Tab", selection: $tab) {
                ForEach(Array(InspectorTab.allCases.enumerated()), id: \.element) { index, item in
                    Text(item.title).tag(item)
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                }
            }
            Toggle("Show Performance", isOn: $showPerformance)
                .keyboardShortcut("p", modifiers: [.command, .option])
            Divider()
        }
    }
}
