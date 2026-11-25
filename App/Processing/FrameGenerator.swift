import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import VideoToolbox

/// Frame generation: turns a slower or irregular camera stream (e.g. 17 fps) into a steady
/// 25 fps stream with Apple's ML frame interpolation (VideoToolbox
/// `VTLowLatencyFrameInterpolation`, macOS 26+).
///
/// Output runs on its own 25 fps clock, delayed by about one camera frame interval so that
/// each output instant falls between two real frames. That delay is the price of
/// interpolation. When the camera already delivers the target rate, frames pass straight
/// through with no added delay.
final class FrameGenerator: @unchecked Sendable {
    /// Called on the generator's queue with each frame to process (BGRA).
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    let targetRate: Double = 25

    private let queue = DispatchQueue(label: "mosaicocam.frame-generation", qos: .userInteractive)
    private let lock = NSLock()
    private var enabled = false

    private struct Stored {
        let buffer: CVPixelBuffer   // in the interpolator's pixel format
        let time: Double            // seconds, host clock
    }
    private var history: [Stored] = []
    private var lastInputTime: Double = 0
    private var inputInterval: Double = 1 / 25   // smoothed
    private var timer: DispatchSourceTimer?

    // Interpolator (owned by `queue`).
    private var processor: VTFrameProcessor?
    private var frameSize: CGSize = .zero
    private var sourcePool: PixelBufferPool?
    private var destinationPool: PixelBufferPool?
    private var bgraPool: PixelBufferPool?
    private var sourceFormat: OSType = kCVPixelFormatType_32BGRA
    private var destinationFormat: OSType = kCVPixelFormatType_32BGRA
    private let transfer = PixelTransfer()
    private var setupError: String?
    /// Phases the processor can produce: k / 2^n for numberOfInterpolatedFrames = n.
    private let interpolationSteps = 3

    // Statistics (under `lock`).
    private var windowStart = CACurrentMediaTime()
    private var inputCount = 0
    private var outputCount = 0
    private var generatedCount = 0
    private var interpolationMsSum = 0.0
    private var status: String?

    static var isSupported: Bool { VTLowLatencyFrameInterpolationConfiguration.isSupported }

    func setEnabled(_ on: Bool) {
        queue.async {
            self.enabled = on
            if !on { self.stopClock() }
        }
    }

    /// One line for the preview overlay, or nil when frame generation is off.
    func statusText() -> String? {
        lock.withLock { status }
    }

    /// Feed a camera frame (any thread).
    func submit(_ pixelBuffer: CVPixelBuffer, time: CMTime) {
        queue.async { self.receive(pixelBuffer, time: time) }
    }

    // MARK: - Input

    private func receive(_ pixelBuffer: CVPixelBuffer, time: CMTime) {
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let t = time.isValid && abs(time.seconds - now) < 1 ? time.seconds : now
        if lastInputTime > 0 {
            let interval = min(max(t - lastInputTime, 0.005), 0.5)
            inputInterval += (interval - inputInterval) * 0.15
        }
        lastInputTime = t
        lock.withLock { inputCount += 1 }

        let cameraRate = 1 / inputInterval
        guard enabled, cameraRate < targetRate * 0.92 else {
            // Off, or the camera is already fast enough: pass through untouched.
            stopClock()
            history.removeAll()
            lock.withLock { outputCount += 1 }
            onFrame?(pixelBuffer, time)
            updateStatus(passthrough: enabled)
            return
        }
        guard prepare(for: pixelBuffer), let sourcePool, let copy = sourcePool.make(), transfer?.transfer(pixelBuffer, to: copy) == true else {
            onFrame?(pixelBuffer, time)
            updateStatus(passthrough: true)
            return
        }
        history.append(Stored(buffer: copy, time: t))
        if history.count > 3 { history.removeFirst(history.count - 3) }
        startClock()
    }

    // MARK: - Output clock

    private func startClock() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now(), repeating: 1 / targetRate, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    private func stopClock() {
        timer?.cancel()
        timer = nil
    }

    private func tick() {
        guard history.count >= 1 else { return }
        // Present one camera interval in the past, so the moment lies between two real frames.
        let delay = inputInterval + 0.004
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let t = now - delay
        let presentation = CMTime(seconds: t, preferredTimescale: 90_000)

        guard let afterIndex = history.firstIndex(where: { $0.time > t }), afterIndex > 0 else {
            // Before the oldest or after the newest frame: show the nearest real frame.
            let nearest = t < history[0].time ? history[0] : history[history.count - 1]
            emit(nearest.buffer, presentation, generated: false)
            return
        }
        let a = history[afterIndex - 1], b = history[afterIndex]
        let phase = (t - a.time) / (b.time - a.time)
        let steps = Double(1 << interpolationSteps)
        let snapped = (phase * steps).rounded() / steps
        if snapped <= 0 { emit(a.buffer, presentation, generated: false); return }
        if snapped >= 1 { emit(b.buffer, presentation, generated: false); return }

        let t0 = CACurrentMediaTime()
        if let generated = interpolate(previous: a, next: b, phase: Float(snapped)) {
            lock.withLock { interpolationMsSum += (CACurrentMediaTime() - t0) * 1000 }
            emit(generated, presentation, generated: true)
        } else {
            emit(phase < 0.5 ? a.buffer : b.buffer, presentation, generated: false)
        }
    }

    private func emit(_ buffer: CVPixelBuffer, _ time: CMTime, generated: Bool) {
        guard let bgra = toBGRA(buffer) else { return }
        lock.withLock {
            outputCount += 1
            if generated { generatedCount += 1 }
        }
        onFrame?(bgra, time)
        updateStatus(passthrough: false)
    }

    private func updateStatus(passthrough: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let now = CACurrentMediaTime()
        let elapsed = now - windowStart
        guard elapsed >= 0.5 else { return }
        let cameraFPS = Double(inputCount) / elapsed
        let outputFPS = Double(outputCount) / elapsed
        if !enabled {
            status = nil
        } else if let setupError {
            status = "Frame generation unavailable: \(setupError)"
        } else if passthrough {
            status = String(format: "Frame generation idle: camera already %.1f fps", cameraFPS)
        } else {
            let share = outputCount > 0 ? Double(generatedCount) / Double(outputCount) * 100 : 0
            let interpolationMs = generatedCount > 0 ? interpolationMsSum / Double(generatedCount) : 0
            status = String(format: "Frame generation: camera %.1f → %.1f fps, %.0f%% generated, %.1f ms each, +%.0f ms delay",
                            cameraFPS, outputFPS, share, interpolationMs, (inputInterval + 0.004) * 1000)
        }
        windowStart = now
        inputCount = 0
        outputCount = 0
        generatedCount = 0
        interpolationMsSum = 0
    }

    // MARK: - Interpolator

    private func prepare(for pixelBuffer: CVPixelBuffer) -> Bool {
        let size = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        if processor != nil, size == frameSize { return true }
        if setupError != nil, size == frameSize { return false }
        processor?.endSession()
        processor = nil
        frameSize = size
        setupError = nil
        history.removeAll()
        guard VTLowLatencyFrameInterpolationConfiguration.isSupported else {
            setupError = "not supported on this Mac"
            return false
        }
        guard let configuration = VTLowLatencyFrameInterpolationConfiguration(
            frameWidth: Int(size.width), frameHeight: Int(size.height), numberOfInterpolatedFrames: interpolationSteps
        ) else {
            setupError = "\(Int(size.width))×\(Int(size.height)) is not supported"
            return false
        }
        let processor = VTFrameProcessor()
        do {
            try processor.startSession(configuration: configuration)
        } catch {
            setupError = error.localizedDescription
            return false
        }
        let formats = configuration.supportedPixelFormats
        sourceFormat = formats.contains(kCVPixelFormatType_32BGRA) ? kCVPixelFormatType_32BGRA : (formats.first ?? kCVPixelFormatType_32BGRA)
        destinationFormat = sourceFormat
        sourcePool = PixelBufferPool(width: Int(size.width), height: Int(size.height), pixelFormat: sourceFormat)
        destinationPool = PixelBufferPool(width: Int(size.width), height: Int(size.height), pixelFormat: destinationFormat)
        bgraPool = PixelBufferPool(width: Int(size.width), height: Int(size.height))
        self.processor = processor
        return true
    }

    private func interpolate(previous: Stored, next: Stored, phase: Float) -> CVPixelBuffer? {
        guard let processor, let destination = destinationPool?.make(),
              let previousFrame = VTFrameProcessorFrame(buffer: previous.buffer, presentationTimeStamp: CMTime(seconds: previous.time, preferredTimescale: 90_000)),
              let sourceFrame = VTFrameProcessorFrame(buffer: next.buffer, presentationTimeStamp: CMTime(seconds: next.time, preferredTimescale: 90_000)),
              let destinationFrame = VTFrameProcessorFrame(buffer: destination, presentationTimeStamp: CMTime(seconds: previous.time + Double(phase) * (next.time - previous.time), preferredTimescale: 90_000)),
              let parameters = VTLowLatencyFrameInterpolationParameters(
                  sourceFrame: sourceFrame, previousFrame: previousFrame, interpolationPhase: [phase], destinationFrames: [destinationFrame]
              ) else { return nil }
        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var failed = false
        processor.process(parameters: parameters) { _, error in
            failed = error != nil
            semaphore.signal()
        }
        semaphore.wait()
        return failed ? nil : destination
    }

    /// Hands BGRA to the rest of the pipeline. Non-BGRA buffers go through Core Image with
    /// alpha forced to 1 (some VideoToolbox processors leave alpha undefined).
    private func toBGRA(_ buffer: CVPixelBuffer) -> CVPixelBuffer? {
        if CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA { return buffer }
        guard let output = bgraPool?.make() else { return nil }
        let image = CIImage(cvPixelBuffer: buffer).settingAlphaOne(in: CGRect(origin: .zero, size: frameSize))
        GPUContext.shared.ciContext.render(image, to: output, bounds: CGRect(origin: .zero, size: frameSize), colorSpace: nil)
        return output
    }

    // MARK: - Benchmark

    /// Times one interpolation between two frames at `phase` (milliseconds), for mosaico-bench.
    func benchmarkInterpolation(_ a: CVPixelBuffer, _ b: CVPixelBuffer, phase: Float, iterations: Int) -> (ms: Double, error: String?) {
        queue.sync {
            guard prepare(for: a), let sourcePool, let copyA = sourcePool.make(), let copyB = sourcePool.make(),
                  transfer?.transfer(a, to: copyA) == true, transfer?.transfer(b, to: copyB) == true else {
                return (0, setupError ?? "could not prepare frames")
            }
            let first = Stored(buffer: copyA, time: 1.0), second = Stored(buffer: copyB, time: 1.0 + 1 / 17.0)
            var total = 0.0
            for index in 0..<(iterations + 3) {
                let t0 = CACurrentMediaTime()
                guard let result = interpolate(previous: first, next: second, phase: phase) else { return (0, "interpolation failed") }
                _ = toBGRA(result)
                if index >= 3 { total += (CACurrentMediaTime() - t0) * 1000 }
            }
            return (total / Double(iterations), nil)
        }
    }
}
