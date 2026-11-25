import CoreImage
import CoreMedia
import CoreVideo
import Foundation

/// A synthetic 1280×720, 25 fps camera: moving colour bars, a fine resolution chart and a
/// clock. Lets you try filters, super-resolution and the virtual camera without hardware.
final class TestPatternSource: @unchecked Sendable {
    static let deviceID = "mosaicocam.test-pattern"
    static let device = CameraDevice(id: deviceID, name: "Test pattern (no camera)", model: "synthetic", isMosaico: false)

    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?

    private let queue = DispatchQueue(label: "mosaicocam.test-pattern", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private let pool = PixelBufferPool(width: 1280, height: 720)
    private var frameIndex: Int64 = 0
    private lazy var chart: CIImage = makeChart()

    func start() {
        queue.async { [weak self] in
            guard let self, self.timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: self.queue)
            timer.schedule(deadline: .now(), repeating: 1.0 / 25, leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        queue.async {
            self.timer?.cancel()
            self.timer = nil
        }
    }

    private func tick() {
        frameIndex += 1
        guard let buffer = makeFrame(at: Double(frameIndex) / 25) else { return }
        onFrame?(buffer, CMTime(value: frameIndex, timescale: 25))
    }

    /// Renders the pattern as it looks `t` seconds in.
    func makeFrame(at t: Double) -> CVPixelBuffer? {
        guard let pool, let buffer = pool.make() else { return nil }
        let size = CGRect(x: 0, y: 0, width: 1280, height: 720)

        let gradient = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 640 + 600 * cos(t * 0.6), y: 0),
            "inputPoint1": CIVector(x: 640 - 600 * cos(t * 0.6), y: 720),
            "inputColor0": CIColor(red: 0.85, green: 0.35, blue: 0.25),
            "inputColor1": CIColor(red: 0.15, green: 0.45, blue: 0.85),
        ])!.outputImage!.cropped(to: size)
        let clock = text(String(format: "MosaicoCam test pattern   %06.2f s", t), size: 34)
            .transformed(by: CGAffineTransform(translationX: 40, y: 640))
        let image = clock
            .composited(over: chart.transformed(by: CGAffineTransform(translationX: 690, y: 80)))
            .composited(over: gradient)
        GPUContext.shared.ciContext.render(image, to: buffer, bounds: size, colorSpace: nil)
        return buffer
    }

    private func text(_ string: String, size: CGFloat) -> CIImage {
        let filter = CIFilter(name: "CITextImageGenerator", parameters: [
            "inputText": string, "inputFontName": "Menlo-Bold", "inputFontSize": size, "inputScaleFactor": 1,
        ])!
        return filter.outputImage ?? CIImage.empty()
    }

    /// Fine detail that shows what upscaling does: line pairs, a zone plate and small text.
    private func makeChart() -> CIImage {
        let checker = CIFilter(name: "CICheckerboardGenerator", parameters: [
            "inputWidth": 3, "inputColor0": CIColor.white, "inputColor1": CIColor.black, kCIInputSharpnessKey: 1,
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 240, height: 240))
        let stripes = CIFilter(name: "CIStripesGenerator", parameters: [
            "inputWidth": 2, "inputColor0": CIColor.white, "inputColor1": CIColor.black, kCIInputSharpnessKey: 1,
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 240, height: 240))
            .transformed(by: CGAffineTransform(translationX: 260, y: 0))
        var lines = CIImage.empty()
        for (index, line) in ["The quick brown fox jumps", "over the lazy dog 0123456789", "ESP-Mosaico · Core ML · ANE"].enumerated() {
            lines = text(line, size: CGFloat(18 - index * 3))
                .transformed(by: CGAffineTransform(translationX: 0, y: CGFloat(280 + 40 * (2 - index))))
                .composited(over: lines)
        }
        let background = CIImage(color: CIColor(red: 0.95, green: 0.95, blue: 0.93)).cropped(to: CGRect(x: -20, y: -20, width: 540, height: 420))
        return lines.composited(over: stripes.composited(over: checker)).composited(over: background)
    }
}
