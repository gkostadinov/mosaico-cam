@preconcurrency import AVFoundation
import CoreMedia
import Foundation

/// A camera the user can pick.
struct CameraDevice: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let model: String
    let isMosaico: Bool
    /// Another app's virtual camera (Camo, OBS, …): never picked automatically.
    var isVirtual = false
}

/// Reads frames from one camera with AVFoundation, as BGRA.
final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    /// Called on the capture queue for every frame.
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    /// Called on the main queue when the session stops on its own (e.g. camera unplugged).
    var onInterruption: ((String) -> Void)?

    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "mosaicocam.capture.session")
    private let videoQueue = DispatchQueue(label: "mosaicocam.capture.video", qos: .userInteractive)
    private var currentInput: AVCaptureDeviceInput?

    /// USB IDs of the ESP-Mosaico board in webcam mode (VID 0x303A, PID 0x8102).
    static let mosaicoModelMarker = "VendorID_12346 ProductID_33026"

    static func isMosaico(_ device: AVCaptureDevice) -> Bool {
        device.localizedName.range(of: "ESP-Mosaico", options: .caseInsensitive) != nil
            || device.modelID.contains(mosaicoModelMarker)
    }

    /// Our own virtual camera must never be an input, or the picture would loop back on itself.
    static func isOwnVirtualCamera(_ device: AVCaptureDevice) -> Bool {
        device.uniqueID == VirtualCameraConfig.deviceID.uuidString || device.localizedName == VirtualCameraConfig.deviceName
    }

    static func availableDevices() -> [CameraDevice] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .builtInWideAngleCamera, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        )
        let virtualTransport = Int32(bitPattern: 0x7669_7274) // 'virt'
        func rank(_ device: CameraDevice) -> Int { device.isMosaico ? 0 : (device.isVirtual ? 2 : 1) }
        return discovery.devices
            .filter { !isOwnVirtualCamera($0) }
            .map {
                CameraDevice(id: $0.uniqueID, name: $0.localizedName, model: $0.modelID, isMosaico: isMosaico($0),
                             isVirtual: $0.transportType == virtualTransport)
            }
            .sorted { (rank($0), $0.name) < (rank($1), $1.name) }
    }

    override init() {
        super.init()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.setSampleBufferDelegate(self, queue: videoQueue)
        NotificationCenter.default.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            self?.onInterruption?(error?.localizedDescription ?? "The camera stopped")
        }
    }

    /// Opens `deviceID`, choosing the largest format up to `maxHeight` (16:9 preferred) at up to `frameRate`.
    /// Calls `completion` on the main queue with a description of the active format, or an error.
    func start(deviceID: String, maxHeight: Int = 720, frameRate: Double = 30, completion: @escaping @Sendable (Result<String, Error>) -> Void) {
        sessionQueue.async {
            do {
                let description = try self.configure(deviceID: deviceID, maxHeight: maxHeight, frameRate: frameRate)
                if !self.session.isRunning { self.session.startRunning() }
                DispatchQueue.main.async { completion(.success(description)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    func stop() {
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    private func configure(deviceID: String, maxHeight: Int, frameRate: Double) throws -> String {
        guard let device = AVCaptureDevice(uniqueID: deviceID) else {
            throw NSError(domain: "MosaicoCam", code: 1, userInfo: [NSLocalizedDescriptionKey: "The camera is not connected"])
        }
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        if let currentInput { session.removeInput(currentInput) }
        guard session.canAddInput(input) else {
            throw NSError(domain: "MosaicoCam", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cannot use \(device.localizedName)"])
        }
        session.addInput(input)
        currentInput = input
        if !session.outputs.contains(output), session.canAddOutput(output) {
            session.addOutput(output)
        }

        // Prefer 16:9, then the largest size up to maxHeight, then the highest frame rate.
        let formats = device.formats.filter {
            CMVideoFormatDescriptionGetDimensions($0.formatDescription).height <= Int32(maxHeight)
        }
        func score(_ format: AVCaptureDevice.Format) -> (Int, Int32, Double) {
            let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let wide = abs(Double(d.width) / Double(d.height) - 16.0 / 9.0) < 0.01 ? 1 : 0
            let rate = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            return (wide, d.height, min(rate, frameRate))
        }
        let chosen = formats.max { score($0) < score($1) } ?? device.activeFormat
        try device.lockForConfiguration()
        device.activeFormat = chosen
        var rate = frameRate
        if let range = chosen.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
            // Run at the camera's fastest rate, capped at `frameRate` (the ESP-Mosaico sensor tops out at 25).
            let duration = range.maxFrameRate <= frameRate ? range.minFrameDuration : CMTime(value: 1, timescale: CMTimeScale(frameRate))
            device.activeVideoMinFrameDuration = duration
            rate = 1 / duration.seconds
        }
        device.unlockForConfiguration()

        let d = CMVideoFormatDescriptionGetDimensions(chosen.formatDescription)
        let codec = CMFormatDescriptionGetMediaSubType(chosen.formatDescription)
        return "\(device.localizedName): \(d.width)×\(d.height) \(fourCC(codec)) @ \(Int(rate.rounded())) fps"
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame?(pixelBuffer, sampleBuffer.presentationTimeStamp)
    }
}

private func fourCC(_ value: FourCharCode) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8((value >> $0) & 0xFF) }
    let text = String(bytes: bytes, encoding: .ascii) ?? "\(value)"
    return text == "dmb1" ? "MJPEG" : text
}
