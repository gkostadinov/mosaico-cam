import AppKit
import SwiftUI

/// The steps between a fresh install and a working camera and microphone.
struct SetupChecklist {
    struct Item: Identifiable {
        let id: String
        let symbol: String
        let title: String
        let detail: String
        let done: Bool
        var required = true
        var action: (title: String, run: () -> Void)?
    }

    @MainActor
    static func items(for model: AppModel) -> [Item] {
        let ext = model.extensionManager
        var cameraExtension: Item {
            switch ext.status {
            case .active:
                return Item(id: "camera", symbol: "video.badge.checkmark", title: "Virtual camera",
                            detail: "“\(VirtualCameraConfig.deviceName)” is ready for FaceTime, Zoom, Photo Booth and browsers.", done: true)
            case .needsApproval:
                return Item(id: "camera", symbol: "video", title: "Allow the virtual camera",
                            detail: "Switch MosaicoCam on in System Settings → General → Login Items & Extensions → Camera Extensions.",
                            done: false, action: ("Open Settings", { openSettings("x-apple.systempreferences:com.apple.LoginItems-Settings.extension") }))
            case .installing:
                return Item(id: "camera", symbol: "video", title: "Virtual camera", detail: "Installing…", done: false)
            default:
                return Item(id: "camera", symbol: "video", title: "Install the virtual camera",
                            detail: ext.isInApplicationsFolder ? ext.status.text : "Move MosaicoCam to the Applications folder first.",
                            done: false, action: ext.isInApplicationsFolder ? ("Install", { ext.install() }) : nil)
            }
        }
        return [
            Item(id: "camera-access", symbol: "web.camera", title: "Camera access",
                 detail: model.cameraAuthorized ? "MosaicoCam can read your cameras." : "Needed to read the board's camera.",
                 done: model.cameraAuthorized,
                 action: model.cameraAuthorized ? nil : ("Open Settings", { openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") })),
            cameraExtension,
            Item(id: "mic-driver", symbol: "mic.badge.plus", title: model.virtualMicInstalled ? "Virtual microphone" : "Install the virtual microphone",
                 detail: model.micDriverUpdateAvailable
                    ? "A newer driver is in this version of MosaicoCam."
                    : (model.virtualMicInstalled
                       ? "“\(VirtualMicConfig.micName)” carries your filtered voice to call apps."
                       : "A Core Audio driver: macOS asks for an administrator's password once."),
                 done: model.virtualMicInstalled,
                 action: VirtualMicInstaller.bundledURL == nil || (model.virtualMicInstalled && !model.micDriverUpdateAvailable)
                    ? nil : (model.virtualMicInstalled ? "Update…" : "Install…", { model.installVirtualMic() })),
            Item(id: "mic-access", symbol: "mic", title: "Microphone access",
                 detail: model.micAuthorized ? "MosaicoCam listens only while an app records its microphone." : "Needed to clean up the board's microphone.",
                 done: model.micAuthorized,
                 action: model.micAuthorized ? nil : ("Allow", { model.requestMicAccess() })),
            Item(id: "board", symbol: "cpu", title: "ESP-Mosaico board",
                 detail: model.devices.contains(where: \.isMosaico) || model.mics.contains(where: \.isMosaico)
                    ? "Connected in webcam mode."
                    : "On the board, open Tools → Webcam. Any other camera and microphone work too.",
                 done: model.devices.contains(where: \.isMosaico) || model.mics.contains(where: \.isMosaico), required: false),
        ]
    }

    static func openSettings(_ url: String) {
        if let url = URL(string: url) { NSWorkspace.shared.open(url) }
    }
}

struct SetupChecklistView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(SetupChecklist.items(for: model)) { item in
                HStack(alignment: .top, spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(item.done ? Color.green.opacity(0.18) : (item.required ? Color.orange.opacity(0.18) : Color.secondary.opacity(0.12)))
                            .frame(width: 32, height: 32)
                        Image(systemName: item.done ? "checkmark" : item.symbol)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(item.done ? .green : (item.required ? .orange : .secondary))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).font(.headline)
                        Text(item.detail).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    if let action = item.action {
                        Button(action.title, action: action.run)
                            .controlSize(.small)
                    }
                }
            }
            if let message = model.micInstallMessage {
                Text(message).font(.caption).foregroundStyle(.orange)
            }
        }
    }
}

/// First launch: what MosaicoCam does, and the steps left.
struct SetupSheet: View {
    @Bindable var model: AppModel
    let done: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 88, height: 88)
                Text("Welcome to MosaicoCam")
                    .font(.largeTitle.weight(.semibold))
                Text("Your ESP-Mosaico as a 4K camera and a clean microphone, in every call app.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 30)
            .padding(.bottom, 22)
            .padding(.horizontal, 30)

            SetupChecklistView(model: model)
                .padding(20)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 26)

            HStack {
                Text("You can come back to this from the toolbar.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Get Started", action: done)
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
            }
            .padding(26)
        }
        .frame(width: 560)
    }
}
