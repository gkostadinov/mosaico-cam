import CoreMedia
import CoreVideo
import Foundation

/// Values shared by the app and the camera extension. Both sides must agree on them.
enum VirtualCameraConfig {
    /// Name that FaceTime, Zoom, Photo Booth and browsers show in their camera menus.
    static let deviceName = "MosaicoCam"
    static let manufacturer = "MosaicoCam"
    static let model = "MosaicoCam Virtual Camera"

    /// Fixed IDs so the app can find the extension's device and streams again after restarts.
    static let deviceID = UUID(uuidString: "9B6C2F4E-1D7A-4E8B-A3C5-5F0E2D9B7A41")!
    static let sourceStreamID = UUID(uuidString: "C3A1E7D2-6B4F-4A9E-8D21-7E5F3B0C9A12")!
    static let sinkStreamID = UUID(uuidString: "4F8D2B6A-9C1E-4D7B-B5A3-2E6C8F0D1B93")!

    /// The camera extension's bundle ID: the app's own bundle ID plus ".camera-extension"
    /// (both come from MOSAICO_BUNDLE_ID_PREFIX in Config/). Only meaningful in the app process.
    static var extensionBundleIdentifier: String {
        (Bundle.main.bundleIdentifier ?? "") + ".camera-extension"
    }

    /// The pixel format the virtual camera hands to clients: NV12 video range, like a real webcam.
    static let pixelFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

    /// Resolutions the virtual camera offers. Index 0 is the default a client gets.
    static let outputSizes: [CMVideoDimensions] = [
        CMVideoDimensions(width: 3840, height: 2160),
        CMVideoDimensions(width: 2560, height: 1440),
        CMVideoDimensions(width: 1920, height: 1080),
        CMVideoDimensions(width: 1280, height: 720),
    ]

    /// Frame rates (frames per second) the virtual camera advertises.
    static let frameRates: [Int32] = [30, 25]
    static let defaultFrameRate: Int32 = 25
}
