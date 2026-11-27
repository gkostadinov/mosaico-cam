import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Video denoising across frames with Apple's temporal noise filter (VideoToolbox, macOS 26).
///
/// A single-frame filter can't tell skin texture from sensor noise, so it smooths both (the
/// "plastic" look). This one compares each frame with the ones before it: noise differs from
/// frame to frame and averages away, while pores, stubble and hair are the same in every frame
/// and stay. Only past frames are used, so it adds no delay.
///
/// The filter takes Apple's compressed 4:2:0 formats, so frames go BGRA → lossless YUV → filter
/// → BGRA, each step on the GPU. Not thread-safe: call it from one queue.
final class TemporalDenoiser {
    static var isSupported: Bool { VTTemporalNoiseFilterConfiguration.isSupported }

    private var processor: VTFrameProcessor?
    private var configuration: VTTemporalNoiseFilterConfiguration?
    private var width = 0, height = 0
    private var toYUV: VTPixelTransferSession?
    private var toBGRA: VTPixelTransferSession?
    private var sourcePool: CVPixelBufferPool?
    private var destinationPool: CVPixelBufferPool?
    private var outputPool: CVPixelBufferPool?
    private var previous: [VTFrameProcessorFrame] = []
    private var maxPrevious = 1
    private var strength: Float = -1
    private var lastTime = CMTime.invalid
    /// Why it isn't working, for the stats overlay (nil while it works).
    private(set) var problem: String?

    /// Forgets the history (camera switched, denoise turned off).
    func reset() {
        previous.removeAll()
        lastTime = .invalid
    }

    /// The denoised frame, or nil (first frame, or a failure: then the caller uses the input).
    func process(_ input: CVPixelBuffer, time: CMTime, strength newStrength: Float) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(input), h = CVPixelBufferGetHeight(input)
        if w != width || h != height || processor == nil {
            guard setUp(width: w, height: h) else { return nil }
        }
        guard let processor, let toYUV, let toBGRA, let sourcePool, let destinationPool, let outputPool else { return nil }
        // Timestamps must increase; a jump back means a new stream.
        if lastTime.isValid, time <= lastTime { reset() }
        lastTime = time

        guard let source = makeBuffer(sourcePool), let destination = makeBuffer(destinationPool),
              let output = makeBuffer(outputPool) else { return nil }
        guard VTPixelTransferSessionTransferImage(toYUV, from: input, to: source) == noErr else {
            problem = "Couldn't convert the frame for denoising"
            return nil
        }
        guard let sourceFrame = VTFrameProcessorFrame(buffer: source, presentationTimeStamp: time) else { return nil }
        defer {
            previous.append(sourceFrame)
            if previous.count > maxPrevious { previous.removeFirst(previous.count - maxPrevious) }
        }
        // It needs at least one reference frame: the first frame goes through as it is.
        guard !previous.isEmpty,
              let destinationFrame = VTFrameProcessorFrame(buffer: destination, presentationTimeStamp: time) else { return nil }

        let changed = newStrength != strength
        strength = newStrength
        guard let parameters = VTTemporalNoiseFilterParameters(
            sourceFrame: sourceFrame, nextFrames: [], previousFrames: previous, destinationFrame: destinationFrame,
            filterStrength: max(0, min(1, newStrength)), hasDiscontinuity: changed) else { return nil }

        // The filter runs asynchronously on the GPU; this queue waits for it (a few ms).
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var failure: Error?
        processor.process(parameters: parameters) { _, error in
            failure = error
            done.signal()
        }
        guard done.wait(timeout: .now() + .milliseconds(200)) == .success, failure == nil else {
            problem = "Temporal denoise failed: \(failure?.localizedDescription ?? "timed out")"
            reset()
            return nil
        }
        guard VTPixelTransferSessionTransferImage(toBGRA, from: destination, to: output) == noErr else {
            problem = "Couldn't convert the denoised frame back"
            return nil
        }
        CVBufferPropagateAttachments(input, output)
        problem = nil
        return output
    }

    private func setUp(width w: Int, height h: Int) -> Bool {
        tearDown()
        guard Self.isSupported else {
            problem = "Temporal denoise needs macOS 26 on Apple silicon"
            return false
        }
        // Prefer the lossless 8-bit 4:2:0 format (no generation loss on the way through).
        let formats = VTTemporalNoiseFilterConfiguration.supportedSourcePixelFormats
        let preferred: [OSType] = [kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange,
                                   kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarFullRange]
        guard let format = preferred.first(where: formats.contains) ?? formats.first,
              let configuration = VTTemporalNoiseFilterConfiguration(frameWidth: w, frameHeight: h, sourcePixelFormat: format) else {
            problem = "Temporal denoise doesn't support \(w)×\(h)"
            return false
        }
        let processor = VTFrameProcessor()
        do {
            try processor.startSession(configuration: configuration)
        } catch {
            problem = "Temporal denoise didn't start: \(error.localizedDescription)"
            return false
        }
        var yuv: VTPixelTransferSession?, bgra: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &yuv)
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &bgra)
        guard let yuv, let bgra else { return false }
        // BGRA from the camera → BT.709 YUV, and back with the same matrix.
        VTSessionSetProperty(yuv, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTSessionSetProperty(yuv, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(yuv, key: kVTPixelTransferPropertyKey_DestinationTransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)

        let outputAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        guard let sourcePool = Self.pool(configuration.sourcePixelBufferAttributes),
              let destinationPool = Self.pool(configuration.destinationPixelBufferAttributes),
              let outputPool = Self.pool(outputAttributes) else {
            problem = "Couldn't allocate denoise buffers"
            return false
        }
        self.processor = processor
        self.configuration = configuration
        self.toYUV = yuv
        self.toBGRA = bgra
        self.sourcePool = sourcePool
        self.destinationPool = destinationPool
        self.outputPool = outputPool
        // Two past frames: most of the gain, little memory and time.
        maxPrevious = max(1, min(2, configuration.previousFrameCount ?? 1))
        width = w
        height = h
        problem = nil
        return true
    }

    private func tearDown() {
        processor?.endSession()
        processor = nil
        configuration = nil
        if let toYUV { VTPixelTransferSessionInvalidate(toYUV) }
        if let toBGRA { VTPixelTransferSessionInvalidate(toBGRA) }
        toYUV = nil
        toBGRA = nil
        sourcePool = nil
        destinationPool = nil
        outputPool = nil
        reset()
        width = 0
        height = 0
    }

    deinit { tearDown() }

    private static func pool(_ attributes: [String: Any]) -> CVPixelBufferPool? {
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 4] as CFDictionary,
                                attributes as CFDictionary, &pool)
        return pool
    }

    private func makeBuffer(_ pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }
}
