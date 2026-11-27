import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore

/// Live numbers shown in the preview's overlay.
struct ProcessingStats: Equatable, Sendable {
    var cameraFPS: Double = 0
    var outputFPS: Double = 0
    var droppedFPS: Double = 0
    var segmentMs: Double = 0
    var faceMs: Double = 0
    var facesFound = 0
    var filterMs: Double = 0
    var upscaleMs: Double = 0
    var postMs: Double = 0
    var totalMs: Double = 0
    var cameraSize: CGSize = .zero
    var upscaleInputSize: CGSize = .zero
    var outputSize: CGSize = .zero
    var engineSummary = ""
    var engineError: String?
    /// Filled in by the app when frame generation is on.
    var frameGeneration: String?
}

/// Timings of one processed frame, in milliseconds.
struct FrameTimings: Sendable {
    var segment: Double = 0
    var faces: Double = 0
    var filter: Double = 0
    var upscale: Double = 0
    var post: Double = 0
    var convert: Double = 0
    /// Segmentation runs in parallel with the other stages, so it is not part of the total.
    var total: Double { filter + upscale + post + convert }
}

/// Runs camera frames through filters → super-resolution → post-processing on one serial
/// queue. Frames that arrive while a frame is in flight replace each other, so the output
/// always shows the newest camera frame and the pipeline never builds up latency.
final class FrameProcessor: @unchecked Sendable {
    /// Final BGRA frame at the output size, for the preview. Called on the processing queue.
    var onPreviewFrame: ((CVPixelBuffer, CMTime) -> Void)?
    /// Final NV12 frame at the output size, for the virtual camera. Called on the processing queue.
    var onOutputFrame: ((CVPixelBuffer, CMTime) -> Void)?
    /// Called about twice a second on the processing queue.
    var onStats: ((ProcessingStats) -> Void)?
    /// Whether anyone needs the NV12 output (saves a conversion when nobody listens).
    var wantsOutputFrames = true

    private let queue = DispatchQueue(label: "mosaicocam.processing", qos: .userInteractive)
    private let lock = NSLock()
    private var pending: (CVPixelBuffer, CMTime)?
    private var busy = false

    // Configuration, written under `lock`, read on `queue`.
    private var settings = FilterSettings.default
    private var upscaleConfiguration: UpscaleConfiguration
    private var compare = false
    private var configurationChanged = true
    private var snapshotRequest: URL?

    // Person segmentation runs on its own queue, overlapped with the rest of the pipeline;
    // each frame uses the newest finished mask (at most one frame old).
    private let segmentQueue = DispatchQueue(label: "mosaicocam.segmentation", qos: .userInitiated)
    private var segmenter: PersonSegmenter?
    private var latestMask: CIImage?
    private var segmentBusy = false
    private var segmentMs: Double = 0

    // Face detection works the same way, on its own queue.
    private let faceQueue = DispatchQueue(label: "mosaicocam.faces", qos: .userInitiated)
    private var faceDetector: FaceDetector?
    private var latestFaces: [CGRect] = []
    private var latestFacesTime: CFTimeInterval = 0
    private var faceBusy = false
    private var faceMs: Double = 0

    // Owned by `queue`.
    private let pipeline = FilterPipeline()
    /// Denoise across frames (keeps skin texture); the single-frame filter is only a fallback.
    private let denoiser = TemporalDenoiser()
    private let framer = AutoFramer()
    private let autoLight = AutoLight()
    private var upscaler: Upscaler?
    private var engineError: String?
    private var inputPool: PixelBufferPool?
    private var outputPool: PixelBufferPool?
    private var postPool: PixelBufferPool?
    private var nv12Pool: PixelBufferPool?
    private let nv12Transfer = PixelTransfer()

    // Statistics, under `lock`.
    private var cameraFrames = 0
    private var droppedFrames = 0
    private var outputFrames = 0
    private var timingSum = FrameTimings()
    private var statsWindowStart = CACurrentMediaTime()
    private var cameraSize: CGSize = .zero

    init(upscale: UpscaleConfiguration) {
        upscaleConfiguration = upscale
    }

    func update(settings: FilterSettings) {
        lock.withLock { self.settings = settings }
    }

    func update(upscale: UpscaleConfiguration) {
        lock.withLock {
            guard upscale != upscaleConfiguration else { return }
            upscaleConfiguration = upscale
            configurationChanged = true
        }
    }

    func setCompare(_ enabled: Bool) {
        lock.withLock { compare = enabled }
    }

    /// Saves the next frame's stages as PNGs into `directory`.
    func requestSnapshot(into directory: URL) {
        lock.withLock { snapshotRequest = directory }
    }

    /// The benchmark sets this so every frame waits for its own mask.
    var synchronousSegmentation = false
    /// Benchmark only: face boxes (raw camera pixels) used instead of detection results, so the
    /// face effects can be timed on pictures without people.
    var benchmarkFaces: [CGRect]?

    /// Returns the newest finished person mask and starts segmenting `pixelBuffer` if the
    /// segmenter is idle.
    private func requestMask(for pixelBuffer: CVPixelBuffer, waitForFirst: Bool) -> CIImage? {
        lock.lock()
        let start = !segmentBusy
        if start { segmentBusy = true }
        if segmenter == nil { segmenter = PersonSegmenter() }
        let segmenter = self.segmenter!
        lock.unlock()
        let work = {
            let t0 = CACurrentMediaTime()
            let mask = segmenter.mask(for: pixelBuffer)
            let ms = (CACurrentMediaTime() - t0) * 1000
            self.lock.withLock {
                if mask != nil { self.latestMask = mask }
                self.segmentMs = ms
                self.segmentBusy = false
            }
        }
        if start {
            if waitForFirst { segmentQueue.sync(execute: work) } else { segmentQueue.async(execute: work) }
        }
        return lock.withLock { latestMask }
    }

    /// Returns the newest detected faces (raw camera pixel coordinates) and starts detecting
    /// faces in `pixelBuffer` if the detector is idle.
    private func requestFaces(for pixelBuffer: CVPixelBuffer, waitForFirst: Bool) -> [CGRect] {
        lock.lock()
        let start = !faceBusy
        if start { faceBusy = true }
        if faceDetector == nil { faceDetector = FaceDetector() }
        let detector = faceDetector!
        lock.unlock()
        let work = {
            let t0 = CACurrentMediaTime()
            let faces = detector.faces(in: pixelBuffer)
            let t1 = CACurrentMediaTime()
            self.lock.withLock {
                self.latestFaces = faces
                self.latestFacesTime = t1
                self.faceMs = (t1 - t0) * 1000
                self.faceBusy = false
            }
        }
        if start {
            if waitForFirst { faceQueue.sync(execute: work) } else { faceQueue.async(execute: work) }
        }
        return lock.withLock { latestFaces }
    }

    /// Hand a camera frame to the pipeline. Safe to call from the capture queue.
    func submit(_ pixelBuffer: CVPixelBuffer, time: CMTime) {
        lock.lock()
        cameraFrames += 1
        if busy {
            if pending != nil { droppedFrames += 1 }
            pending = (pixelBuffer, time)
            lock.unlock()
            return
        }
        busy = true
        lock.unlock()
        queue.async { self.run(pixelBuffer, time) }
    }

    private func run(_ pixelBuffer: CVPixelBuffer, _ time: CMTime) {
        autoreleasepool {
            _ = process(pixelBuffer, time: time)
        }
        lock.lock()
        if let next = pending {
            pending = nil
            lock.unlock()
            queue.async { self.run(next.0, next.1) }
        } else {
            busy = false
            lock.unlock()
        }
    }

    /// Processes one frame synchronously. Used directly by the benchmark tool.
    @discardableResult
    func process(_ pixelBuffer: CVPixelBuffer, time: CMTime) -> FrameTimings? {
        lock.lock()
        var settings = self.settings
        let compare = self.compare
        let rebuild = configurationChanged
        let configuration = upscaleConfiguration
        configurationChanged = false
        let snapshot = snapshotRequest
        snapshotRequest = nil
        cameraSize = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        lock.unlock()

        if rebuild || upscaler == nil { rebuildUpscaler(configuration) }
        guard let upscaler, let inputPool, let outputPool else { return nil }
        let gpu = GPUContext.shared
        var timings = FrameTimings()

        // 0. Denoise across frames, before anything else (the analysis sees a cleaner picture
        //    too). Apple's temporal filter averages noise away over frames and keeps the texture
        //    that is the same in each; the single-frame filter in the pipeline is the fallback.
        var pixelBuffer = pixelBuffer
        var denoiseMs = 0.0
        if settings.denoise > 0.001 && TemporalDenoiser.isSupported {
            let start = CACurrentMediaTime()
            if let clean = denoiser.process(pixelBuffer, time: time, strength: Float(settings.denoise)) {
                pixelBuffer = clean
            }
            settings.denoise = 0
            denoiseMs = (CACurrentMediaTime() - start) * 1000
        } else {
            denoiser.reset()
        }

        // 1. Analysis on parallel queues: person mask (backgrounds) and faces (follow face,
        //    face light, soft skin, auto exposure). Each frame uses the newest finished result.
        var t0 = CACurrentMediaTime()
        let camera = CIImage(cvPixelBuffer: pixelBuffer)
        let orientation = pipeline.orientationTransform(for: camera.extent, settings: settings)
        var context = FilterPipeline.FrameContext()
        if settings.background != .none {
            context.personMask = requestMask(for: pixelBuffer, waitForFirst: synchronousSegmentation)?.transformed(by: orientation)
        } else {
            lock.withLock { latestMask = nil }
        }
        if settings.needsFaces {
            let detected = requestFaces(for: pixelBuffer, waitForFirst: synchronousSegmentation)
            context.faces = (benchmarkFaces ?? detected).map { $0.applying(orientation) }
        } else {
            lock.withLock { latestFaces = [] }
        }
        var t1 = CACurrentMediaTime()
        lock.withLock {
            timings.segment = settings.background != .none ? segmentMs : 0
            timings.faces = settings.needsFaces ? faceMs : 0
        }

        // 2. Framing, automatic light, filters, and scaling into the upscaler's input size.
        t0 = t1
        let orientedExtent = camera.extent.applying(orientation)
        let aspect = upscaler.inputSize.width / upscaler.inputSize.height
        if settings.followFace {
            let bounds = pipeline.baseCrop(extent: orientedExtent, targetAspect: aspect, framing: settings.framing)
            context.framing = framer.crop(faces: context.faces, bounds: bounds, aspect: bounds.width / bounds.height,
                                          framing: settings.followFaceFraming, speed: settings.followFaceSpeed, now: t0)
        } else {
            framer.reset()
        }
        if settings.autoExposure || settings.autoWhiteBalance {
            let measured = camera.transformed(by: orientation).cropped(to: context.framing ?? orientedExtent)
            autoLight.update(image: measured, faces: context.faces, exposure: settings.autoExposure,
                             whiteBalance: settings.autoWhiteBalance, context: gpu.ciContext, now: t0)
            context.autoExposureEV = autoLight.exposureEV
            context.whiteBalanceGains = autoLight.gains
        } else {
            autoLight.reset()
        }
        let filtered = pipeline.apply(camera: camera, context: context, settings: settings, targetSize: upscaler.inputSize)
        guard let input = inputPool.make() else { return nil }
        gpu.ciContext.render(filtered, to: input, bounds: CGRect(origin: .zero, size: upscaler.inputSize), colorSpace: nil)
        t1 = CACurrentMediaTime()
        timings.filter = (t1 - t0) * 1000 + denoiseMs

        // 3. Super-resolution.
        t0 = t1
        guard let upscaled = outputPool.make() else { return nil }
        do {
            try upscaler.upscale(input, into: upscaled, time: time)
        } catch {
            // Keep running on MetalFX until the user changes the super-resolution settings.
            rebuildUpscaler(configuration, failure: error.localizedDescription)
            return nil
        }
        t1 = CACurrentMediaTime()
        timings.upscale = (t1 - t0) * 1000

        // 4. Sharpening and the before/after split view.
        t0 = t1
        var final = upscaled
        let needsPost = settings.sharpen > 0.001 || compare
        if needsPost, let postPool, let post = postPool.make() {
            var image = pipeline.sharpen(CIImage(cvPixelBuffer: upscaled), amount: settings.sharpen)
            if compare {
                let reference = CIImage(cvPixelBuffer: input).applyingFilter("CILanczosScaleTransform", parameters: [
                    kCIInputScaleKey: upscaler.outputSize.height / upscaler.inputSize.height,
                    kCIInputAspectRatioKey: (upscaler.outputSize.width / upscaler.inputSize.width) / (upscaler.outputSize.height / upscaler.inputSize.height),
                ])
                let half = CGRect(x: 0, y: 0, width: upscaler.outputSize.width / 2, height: upscaler.outputSize.height)
                let divider = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: 0.8))
                    .cropped(to: CGRect(x: half.maxX - 2, y: 0, width: 4, height: half.height))
                image = divider.composited(over: reference.cropped(to: half)).composited(over: image)
            }
            gpu.ciContext.render(image, to: post, bounds: CGRect(origin: .zero, size: upscaler.outputSize), colorSpace: nil)
            final = post
        }
        t1 = CACurrentMediaTime()
        timings.post = (t1 - t0) * 1000

        // 5. NV12 for the virtual camera.
        t0 = t1
        if wantsOutputFrames, let nv12Pool, let nv12Transfer, let nv12 = nv12Pool.make(), nv12Transfer.transfer(final, to: nv12) {
            onOutputFrame?(nv12, time)
        }
        t1 = CACurrentMediaTime()
        timings.convert = (t1 - t0) * 1000

        onPreviewFrame?(final, time)
        if let snapshot { saveSnapshot(camera: camera, input: input, upscaled: upscaled, final: final, upscaler: upscaler, into: snapshot) }
        record(timings)
        return timings
    }

    private func rebuildUpscaler(_ configuration: UpscaleConfiguration, failure: String? = nil) {
        upscaler = nil
        // Requested engine first (unless it just failed), then Apple's low-latency ML, then MetalFX.
        var candidates: [UpscaleConfiguration] = failure == nil ? [configuration] : []
        for engine in [UpscaleEngineKind.appleLowLatency, .metalFX] where engine != configuration.engine {
            var fallback = configuration
            fallback.engine = engine
            fallback.lowLatencyFactor = 1.5
            candidates.append(fallback)
        }
        engineError = failure
        for candidate in candidates {
            do {
                upscaler = try UpscalerFactory.make(candidate)
                break
            } catch {
                if engineError == nil { engineError = error.localizedDescription }
            }
        }
        guard let upscaler else { return }
        inputPool = PixelBufferPool(width: Int(upscaler.inputSize.width), height: Int(upscaler.inputSize.height))
        outputPool = PixelBufferPool(width: Int(upscaler.outputSize.width), height: Int(upscaler.outputSize.height))
        postPool = PixelBufferPool(width: Int(upscaler.outputSize.width), height: Int(upscaler.outputSize.height))
        nv12Pool = PixelBufferPool(
            width: Int(upscaler.outputSize.width), height: Int(upscaler.outputSize.height),
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        )
        GPUContext.shared.flushTextureCache()
    }

    private func record(_ timings: FrameTimings) {
        lock.lock()
        outputFrames += 1
        timingSum.segment += timings.segment
        timingSum.faces += timings.faces
        timingSum.filter += timings.filter
        timingSum.upscale += timings.upscale
        timingSum.post += timings.post
        timingSum.convert += timings.convert
        let now = CACurrentMediaTime()
        let elapsed = now - statsWindowStart
        guard elapsed >= 0.5 else {
            lock.unlock()
            return
        }
        let n = Double(max(outputFrames, 1))
        var stats = ProcessingStats()
        stats.cameraFPS = Double(cameraFrames) / elapsed
        stats.outputFPS = Double(outputFrames) / elapsed
        stats.droppedFPS = Double(droppedFrames) / elapsed
        stats.segmentMs = timingSum.segment / n
        stats.faceMs = timingSum.faces / n
        stats.facesFound = latestFaces.count
        stats.filterMs = timingSum.filter / n
        stats.upscaleMs = timingSum.upscale / n
        stats.postMs = (timingSum.post + timingSum.convert) / n
        stats.totalMs = timingSum.total / n
        stats.cameraSize = cameraSize
        cameraFrames = 0
        droppedFrames = 0
        outputFrames = 0
        timingSum = FrameTimings()
        statsWindowStart = now
        lock.unlock()
        stats.upscaleInputSize = upscaler?.inputSize ?? .zero
        stats.outputSize = upscaler?.outputSize ?? .zero
        stats.engineSummary = upscaler?.summary ?? ""
        stats.engineError = engineError
        onStats?(stats)
    }

    private func saveSnapshot(camera: CIImage, input: CVPixelBuffer, upscaled: CVPixelBuffer, final: CVPixelBuffer, upscaler: Upscaler, into directory: URL) {
        let context = GPUContext.shared.ciContext
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let reference = CIImage(cvPixelBuffer: input).applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: upscaler.outputSize.height / upscaler.inputSize.height,
            kCIInputAspectRatioKey: (upscaler.outputSize.width / upscaler.inputSize.width) / (upscaler.outputSize.height / upscaler.inputSize.height),
        ]).cropped(to: CGRect(origin: .zero, size: upscaler.outputSize))
        let images: [(String, CIImage)] = [
            ("1-camera", camera),
            ("2-filtered-input", CIImage(cvPixelBuffer: input)),
            ("3-lanczos-reference", reference),
            ("4-super-resolution", CIImage(cvPixelBuffer: upscaled)),
            ("5-final", CIImage(cvPixelBuffer: final)),
        ]
        for (name, image) in images {
            try? context.writePNGRepresentation(of: image, to: directory.appendingPathComponent("\(name).png"), format: .RGBA8, colorSpace: space)
        }
        let info = "engine: \(upscaler.summary)\n"
        try? info.write(to: directory.appendingPathComponent("engine.txt"), atomically: true, encoding: .utf8)
    }
}
