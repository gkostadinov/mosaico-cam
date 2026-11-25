import Foundation
import Observation
import SystemExtensions

/// Installs, updates and removes the camera system extension.
@MainActor
@Observable
final class ExtensionManager: NSObject {
    enum Status: Equatable {
        case unknown
        case notInstalled
        case installing
        case needsApproval
        case active(version: String)
        case needsReboot
        case removed
        case failed(String)

        var text: String {
            switch self {
            case .unknown: "Checking…"
            case .notInstalled: "Not installed"
            case .installing: "Installing…"
            case .needsApproval: "Waiting for approval in System Settings → General → Login Items & Extensions → Camera Extensions"
            case .active(let version): "Installed and active (build \(version))"
            case .needsReboot: "Installed; restart the Mac to finish"
            case .removed: "Removed"
            case .failed(let message): message
            }
        }
    }

    private(set) var status: Status = .unknown {
        didSet {
            if case .active = status, oldValue != status { onActivated?() }
        }
    }

    /// Called when the extension becomes active (installed, approved or updated).
    @ObservationIgnored var onActivated: (() -> Void)?
    /// Called when an install/update request made by this process finished. Processes only
    /// see camera-extension devices that were active when they started using CoreMediaIO, so
    /// the app relaunches itself if it cannot reach the new camera.
    @ObservationIgnored var onRequestCompleted: (() -> Void)?

    /// System extensions can only be activated from an app in /Applications.
    var isInApplicationsFolder: Bool {
        Bundle.main.bundleURL.path.hasPrefix("/Applications/")
    }

    var bundledVersion: String {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/SystemExtensions/\(VirtualCameraConfig.extensionBundleIdentifier).systemextension")
        return Bundle(url: url)?.infoDictionary?["CFBundleVersion"] as? String ?? "?"
    }

    func refresh() {
        let request = OSSystemExtensionRequest.propertiesRequest(forExtensionWithIdentifier: VirtualCameraConfig.extensionBundleIdentifier, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func install() {
        guard isInApplicationsFolder else {
            status = .failed("Move MosaicoCam.app to /Applications first (see README). macOS only activates camera extensions from there.")
            return
        }
        status = .installing
        let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: VirtualCameraConfig.extensionBundleIdentifier, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func uninstall() {
        let request = OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: VirtualCameraConfig.extensionBundleIdentifier, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    /// Install or update automatically once per launch when running from /Applications,
    /// so a rebuilt app always ships its camera extension. Removal stays manual.
    fileprivate var autoInstallAttempted = false

    fileprivate func autoInstallIfNeeded(installedVersion: String?) {
        guard !autoInstallAttempted, isInApplicationsFolder else { return }
        if installedVersion == nil || installedVersion != bundledVersion {
            autoInstallAttempted = true
            install()
        }
    }

    func uninstallAndStopAutoInstall() {
        autoInstallAttempted = true
        uninstall()
    }
}

extension ExtensionManager: OSSystemExtensionRequestDelegate {
    nonisolated func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        MainActor.assumeIsolated { self.status = .needsApproval }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        MainActor.assumeIsolated {
            switch result {
            case .completed:
                self.refresh()
                self.onRequestCompleted?()
            case .willCompleteAfterReboot:
                self.status = .needsReboot
            @unknown default:
                self.refresh()
            }
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        let nsError = error as NSError
        let message: String
        switch OSSystemExtensionError.Code(rawValue: nsError.code) {
        case .unsupportedParentBundleLocation:
            message = "Move MosaicoCam.app to /Applications and open it from there."
        case .extensionNotFound:
            message = "The camera extension is missing from the app bundle."
        case .codeSignatureInvalid:
            message = "The camera extension's code signature is invalid. Rebuild with your signing team (README)."
        case .requestCanceled:
            message = "The request was cancelled."
        case .authorizationRequired:
            message = "Approve the extension in System Settings → General → Login Items & Extensions."
        default:
            message = "Extension request failed: \(error.localizedDescription) (\(nsError.code))"
        }
        MainActor.assumeIsolated { self.status = .failed(message) }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, foundProperties properties: [OSSystemExtensionProperties]) {
        MainActor.assumeIsolated {
            let enabled = properties.filter { $0.isEnabled && !$0.isUninstalling }
            if let newest = enabled.max(by: { $0.bundleVersion.compare($1.bundleVersion, options: .numeric) == .orderedAscending }) {
                self.status = newest.isAwaitingUserApproval ? .needsApproval : .active(version: newest.bundleVersion)
                self.autoInstallIfNeeded(installedVersion: newest.bundleVersion)
            } else if properties.contains(where: { $0.isAwaitingUserApproval }) {
                self.status = .needsApproval
            } else {
                self.status = .notInstalled
                self.autoInstallIfNeeded(installedVersion: nil)
            }
        }
    }
}
