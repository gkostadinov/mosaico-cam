import CoreMedia
import CoreMediaIO
import CoreText
import CoreVideo
import Foundation
import IOKit.audio
import VideoToolbox
import os.log

private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "MosaicoCam.camera-extension", category: "device")

private func hostTimeNanoseconds() -> UInt64 {
    UInt64(CMClockGetTime(CMClockGetHostTimeClock()).seconds * Double(NSEC_PER_SEC))
}

// MARK: - Provider

final class MosaicoProviderSource: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private var deviceSource: MosaicoDeviceSource!

    init(clientQueue: DispatchQueue?) {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        deviceSource = MosaicoDeviceSource(localizedName: VirtualCameraConfig.deviceName)
        do {
            try provider.addDevice(deviceSource.device)
        } catch {
            fatalError("Failed to add device: \(error.localizedDescription)")
        }
    }

    func connect(to client: CMIOExtensionClient) throws {}

    func disconnect(from client: CMIOExtensionClient) {}

    var availableProperties: Set<CMIOExtensionProperty> {
        [.providerManufacturer, .providerName]
    }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let providerProperties = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) {
            providerProperties.manufacturer = VirtualCameraConfig.manufacturer
        }
        if properties.contains(.providerName) {
            providerProperties.name = VirtualCameraConfig.deviceName
        }
        return providerProperties
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
}

// MARK: - Device

/// One virtual camera with two streams:
/// - a source stream that FaceTime, Zoom, browsers etc. read from, and
/// - a sink stream that the MosaicoCam app writes processed frames into.
/// Frames from the sink are forwarded to the source as they arrive, scaled to the
/// resolution the client picked. While no frames arrive, a placeholder card is shown.
final class MosaicoDeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var sourceStream: MosaicoStreamSource!
    private var sinkStream: MosaicoStreamSource!

    let formats: [CMIOExtensionStreamFormat]

    /// All mutable state below is touched only on this queue.
    private let queue = DispatchQueue(label: "mosaicocam.extension.device", qos: .userInteractive)
    private var activeFormatIndex = 0
    private var frameRate = VirtualCameraConfig.defaultFrameRate
    private var sourceClientCount = 0
    private var sinkClient: CMIOExtensionClient?
    private var sinkRunning = false
    private var lastSinkFrameNanos: UInt64 = 0
    private var idleTimer: DispatchSourceTimer?
    private var pools: [Int: CVPixelBufferPool] = [:]
    private var placeholders: [Int: CVPixelBuffer] = [:]
    private var transferSession: VTPixelTransferSession?
    private var underrunCount = 0

    init(localizedName: String) {
        formats = VirtualCameraConfig.outputSizes.map { size in
            var description: CMVideoFormatDescription?
            let extensions: [CFString: Any] = [
                kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
                kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
                kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
            ]
            CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                codecType: VirtualCameraConfig.pixelFormat,
                width: size.width,
                height: size.height,
                extensions: extensions as CFDictionary,
                formatDescriptionOut: &description
            )
            let durations = VirtualCameraConfig.frameRates.map { CMTime(value: 1, timescale: $0) }
            return CMIOExtensionStreamFormat(
                formatDescription: description!,
                maxFrameDuration: durations.max()!,
                minFrameDuration: durations.min()!,
                validFrameDurations: durations
            )
        }
        super.init()

        device = CMIOExtensionDevice(
            localizedName: localizedName,
            deviceID: VirtualCameraConfig.deviceID,
            legacyDeviceID: nil,
            source: self
        )
        sourceStream = MosaicoStreamSource(
            localizedName: "\(localizedName).Video",
            streamID: VirtualCameraConfig.sourceStreamID,
            direction: .source,
            deviceSource: self
        )
        sinkStream = MosaicoStreamSource(
            localizedName: "\(localizedName).Sink",
            streamID: VirtualCameraConfig.sinkStreamID,
            direction: .sink,
            deviceSource: self
        )
        do {
            try device.addStream(sourceStream.stream)
            try device.addStream(sinkStream.stream)
        } catch {
            fatalError("Failed to add stream: \(error.localizedDescription)")
        }

        var session: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &session)
        if let session {
            VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox)
            VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
            VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationTransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
            VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
            VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_RealTime, value: kCFBooleanTrue)
        }
        transferSession = session
    }

    // MARK: Device properties

    var availableProperties: Set<CMIOExtensionProperty> {
        [.deviceTransportType, .deviceModel]
    }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let deviceProperties = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) {
            deviceProperties.transportType = Int(kIOAudioDeviceTransportTypeVirtual)
        }
        if properties.contains(.deviceModel) {
            deviceProperties.model = VirtualCameraConfig.model
        }
        return deviceProperties
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    // MARK: Stream state (called by the stream sources)

    var currentFormatIndex: Int { queue.sync { activeFormatIndex } }
    var currentFrameDuration: CMTime { queue.sync { CMTime(value: 1, timescale: frameRate) } }
    var currentUnderrunCount: Int { queue.sync { underrunCount } }

    func setActiveFormat(_ index: Int) {
        guard formats.indices.contains(index) else {
            log.error("Invalid format index \(index)")
            return
        }
        queue.async { self.activeFormatIndex = index }
    }

    func setFrameDuration(_ duration: CMTime) {
        guard duration.isValid, duration.seconds > 0 else { return }
        let rate = Int32((1.0 / duration.seconds).rounded())
        queue.async {
            self.frameRate = VirtualCameraConfig.frameRates.contains(rate) ? rate : VirtualCameraConfig.defaultFrameRate
            if self.idleTimer != nil { self.restartIdleTimer() }
        }
    }

    func startSourceStreaming() {
        queue.async {
            self.sourceClientCount += 1
            log.info("Source stream started, clients: \(self.sourceClientCount)")
            if self.idleTimer == nil { self.restartIdleTimer() }
        }
    }

    func stopSourceStreaming() {
        queue.async {
            self.sourceClientCount = max(0, self.sourceClientCount - 1)
            log.info("Source stream stopped, clients: \(self.sourceClientCount)")
            if self.sourceClientCount == 0 {
                self.idleTimer?.cancel()
                self.idleTimer = nil
            }
        }
    }

    func startSinkStreaming(client: CMIOExtensionClient) {
        queue.async {
            self.sinkClient = client
            self.sinkRunning = true
            log.info("Sink stream started")
            self.consumeNextSinkBuffer()
        }
    }

    func stopSinkStreaming() {
        queue.async {
            self.sinkRunning = false
            self.sinkClient = nil
            log.info("Sink stream stopped")
        }
    }

    // MARK: Sink → source forwarding

    private func consumeNextSinkBuffer() {
        guard sinkRunning, let client = sinkClient else { return }
        sinkStream.stream.consumeSampleBuffer(from: client) { [weak self] sampleBuffer, sequenceNumber, _, hasMore, _ in
            guard let self else { return }
            self.queue.async {
                if let sampleBuffer {
                    self.forwardSinkBuffer(sampleBuffer)
                    let output = CMIOExtensionScheduledOutput(
                        sequenceNumber: sequenceNumber,
                        hostTimeInNanoseconds: hostTimeNanoseconds()
                    )
                    self.sinkStream.stream.notifyScheduledOutputChanged(output)
                }
                if sampleBuffer != nil && hasMore {
                    self.consumeNextSinkBuffer()
                } else {
                    if sampleBuffer == nil { self.underrunCount &+= 1 }
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(4)) {
                        self.consumeNextSinkBuffer()
                    }
                }
            }
        }
    }

    private func forwardSinkBuffer(_ sampleBuffer: CMSampleBuffer) {
        lastSinkFrameNanos = hostTimeNanoseconds()
        guard sourceClientCount > 0, let input = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let size = VirtualCameraConfig.outputSizes[activeFormatIndex]
        let matches = CVPixelBufferGetWidth(input) == Int(size.width)
            && CVPixelBufferGetHeight(input) == Int(size.height)
            && CVPixelBufferGetPixelFormatType(input) == VirtualCameraConfig.pixelFormat
        if matches {
            send(input)
        } else if let output = makeBuffer(formatIndex: activeFormatIndex), let transferSession {
            let status = VTPixelTransferSessionTransferImage(transferSession, from: input, to: output)
            if status == noErr {
                send(output)
            } else {
                log.error("Pixel transfer failed: \(status)")
            }
        }
    }

    // MARK: Placeholder while the app is not sending

    private func restartIdleTimer() {
        idleTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now(), repeating: 1.0 / Double(frameRate), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.idleTick() }
        timer.resume()
        idleTimer = timer
    }

    private func idleTick() {
        guard sourceClientCount > 0 else { return }
        let idleNanos = hostTimeNanoseconds() &- lastSinkFrameNanos
        guard lastSinkFrameNanos == 0 || idleNanos > 400_000_000 else { return }
        if let placeholder = placeholder(formatIndex: activeFormatIndex) {
            send(placeholder)
        }
    }

    private func placeholder(formatIndex: Int) -> CVPixelBuffer? {
        if let cached = placeholders[formatIndex] { return cached }
        let size = VirtualCameraConfig.outputSizes[formatIndex]
        guard let rgb = PlaceholderRenderer.render(width: Int(size.width), height: Int(size.height)),
              let output = makeBuffer(formatIndex: formatIndex),
              let transferSession,
              VTPixelTransferSessionTransferImage(transferSession, from: rgb, to: output) == noErr
        else { return nil }
        placeholders[formatIndex] = output
        return output
    }

    // MARK: Helpers

    private func makeBuffer(formatIndex: Int) -> CVPixelBuffer? {
        if pools[formatIndex] == nil {
            let size = VirtualCameraConfig.outputSizes[formatIndex]
            let attributes: [CFString: Any] = [
                kCVPixelBufferWidthKey: Int(size.width),
                kCVPixelBufferHeightKey: Int(size.height),
                kCVPixelBufferPixelFormatTypeKey: VirtualCameraConfig.pixelFormat,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            ]
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
            pools[formatIndex] = pool
        }
        guard let pool = pools[formatIndex] else { return nil }
        var buffer: CVPixelBuffer?
        let aux = [kCVPixelBufferPoolAllocationThresholdKey: 8] as CFDictionary
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool, aux, &buffer)
        if status != kCVReturnSuccess {
            log.error("Out of pixel buffers: \(status)")
            return nil
        }
        return buffer
    }

    private func send(_ pixelBuffer: CVPixelBuffer) {
        var formatDescription: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard let formatDescription else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: frameRate),
            presentationTimeStamp: now,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard let sampleBuffer else { return }
        sourceStream.stream.send(
            sampleBuffer,
            discontinuity: [],
            hostTimeInNanoseconds: UInt64(now.seconds * Double(NSEC_PER_SEC))
        )
    }
}

// MARK: - Streams

final class MosaicoStreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private unowned let deviceSource: MosaicoDeviceSource
    private let direction: CMIOExtensionStream.Direction
    private var sinkClient: CMIOExtensionClient?

    init(localizedName: String, streamID: UUID, direction: CMIOExtensionStream.Direction, deviceSource: MosaicoDeviceSource) {
        self.deviceSource = deviceSource
        self.direction = direction
        super.init()
        stream = CMIOExtensionStream(
            localizedName: localizedName,
            streamID: streamID,
            direction: direction,
            clockType: .hostTime,
            source: self
        )
    }

    var formats: [CMIOExtensionStreamFormat] { deviceSource.formats }

    var activeFormatIndex: Int = 0 {
        didSet {
            if direction == .source { deviceSource.setActiveFormat(activeFormatIndex) }
        }
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        if direction == .sink {
            return [
                .streamActiveFormatIndex, .streamFrameDuration,
                .streamSinkBufferQueueSize, .streamSinkBuffersRequiredForStartup,
                .streamSinkBufferUnderrunCount, .streamSinkEndOfData,
            ]
        }
        return [.streamActiveFormatIndex, .streamFrameDuration]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let streamProperties = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) {
            streamProperties.activeFormatIndex = direction == .source ? deviceSource.currentFormatIndex : activeFormatIndex
        }
        if properties.contains(.streamFrameDuration) {
            streamProperties.frameDuration = deviceSource.currentFrameDuration
        }
        if properties.contains(.streamSinkBufferQueueSize) {
            streamProperties.sinkBufferQueueSize = 2
        }
        if properties.contains(.streamSinkBuffersRequiredForStartup) {
            streamProperties.sinkBuffersRequiredForStartup = 1
        }
        if properties.contains(.streamSinkBufferUnderrunCount) {
            streamProperties.sinkBufferUnderrunCount = deviceSource.currentUnderrunCount
        }
        if properties.contains(.streamSinkEndOfData) {
            streamProperties.sinkEndOfData = 0
        }
        return streamProperties
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        if let index = streamProperties.activeFormatIndex, formats.indices.contains(index) {
            activeFormatIndex = index
        }
        if direction == .source, let duration = streamProperties.frameDuration {
            deviceSource.setFrameDuration(duration)
        }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        if direction == .sink { sinkClient = client }
        return true
    }

    func startStream() throws {
        switch direction {
        case .source:
            deviceSource.startSourceStreaming()
        case .sink:
            guard let sinkClient else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(kCMIOHardwareNotRunningError))
            }
            deviceSource.startSinkStreaming(client: sinkClient)
        @unknown default:
            break
        }
    }

    func stopStream() throws {
        switch direction {
        case .source:
            deviceSource.stopSourceStreaming()
        case .sink:
            deviceSource.stopSinkStreaming()
            sinkClient = nil
        @unknown default:
            break
        }
    }
}

// MARK: - Placeholder card

enum PlaceholderRenderer {
    /// Draws the card a client sees while the MosaicoCam app is not sending frames.
    static func render(width: Int, height: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        let colors = [
            CGColor(srgbRed: 0.07, green: 0.08, blue: 0.11, alpha: 1),
            CGColor(srgbRed: 0.13, green: 0.10, blue: 0.20, alpha: 1),
        ] as CFArray
        if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1]) {
            context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
        }

        let scale = CGFloat(height) / 1080
        drawCentered("MosaicoCam", size: 72 * scale, weight: 0.4, alpha: 1, y: CGFloat(height) * 0.53, in: context, width: width)
        drawCentered("Open the MosaicoCam app to start the camera", size: 30 * scale, weight: 0, alpha: 0.7, y: CGFloat(height) * 0.44, in: context, width: width)
        return buffer
    }

    private static func drawCentered(_ text: String, size: CGFloat, weight: CGFloat, alpha: CGFloat, y: CGFloat, in context: CGContext, width: Int) {
        let base = CTFontCreateUIFontForLanguage(.system, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let traits = [kCTFontWeightTrait: weight] as CFDictionary
        let descriptor = CTFontDescriptorCreateCopyWithAttributes(
            CTFontCopyFontDescriptor(base),
            [kCTFontTraitsAttribute: traits] as CFDictionary
        )
        let font = CTFontCreateWithFontDescriptor(descriptor, size, nil)
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: CGColor(gray: 1, alpha: alpha),
        ]
        let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary))
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        context.textPosition = CGPoint(x: (CGFloat(width) - bounds.width) / 2 - bounds.minX, y: y)
        CTLineDraw(line, context)
    }
}
