import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import Vision

/// Face detection with Vision (runs on the Neural Engine; a few milliseconds per frame).
final class FaceDetector {
    private let request = VNDetectFaceRectanglesRequest()
    private let handler = VNSequenceRequestHandler()

    init() {
        request.revision = VNDetectFaceRectanglesRequestRevision3
    }

    /// Faces in pixel coordinates of `pixelBuffer` (origin bottom-left, like Core Image), largest first.
    func faces(in pixelBuffer: CVPixelBuffer) -> [CGRect] {
        do {
            try handler.perform([request], on: pixelBuffer, orientation: .up)
        } catch {
            return []
        }
        let width = CVPixelBufferGetWidth(pixelBuffer), height = CVPixelBufferGetHeight(pixelBuffer)
        return (request.results ?? [])
            .filter { $0.confidence > 0.5 }
            .map { VNImageRectForNormalizedRect($0.boundingBox, width, height) }
            .sorted { $0.width * $0.height > $1.width * $1.height }
    }
}

/// "Follow face": keeps the people in frame with a smoothed virtual pan and zoom.
/// Small movements inside a dead zone are ignored so the picture doesn't wobble; larger
/// ones are followed with an exponential ease whose speed the user sets.
final class AutoFramer {
    private var current: (center: CGPoint, height: CGFloat)?
    private var goal: CGRect?
    private var lastFaceTime: CFTimeInterval = 0
    private var lastUpdate: CFTimeInterval = 0

    func reset() {
        current = nil
        goal = nil
        lastUpdate = 0
    }

    /// - Parameters:
    ///   - faces: face rectangles in the oriented camera frame.
    ///   - bounds: the area the crop must stay inside (the full 16:9 picture).
    ///   - aspect: crop width / height.
    ///   - framing: 0 = wide (upper body), 1 = tight (head and shoulders).
    ///   - speed: 0 = slow and smooth, 1 = fast.
    func crop(faces: [CGRect], bounds: CGRect, aspect: CGFloat, framing: Double, speed: Double, now: CFTimeInterval) -> CGRect {
        var target = bounds
        if let union = faces.prefix(4).reduce(nil as CGRect?, { $0?.union($1) ?? $1 }) {
            lastFaceTime = now
            let faceShare = 0.16 + 0.24 * framing          // face height as a share of the crop height
            var height = max(union.height / faceShare, union.width * 1.8 / aspect)
            height = min(max(height, bounds.height / 3), bounds.height)
            // Face centre 40% from the top: natural headroom.
            target = clamp(CGRect(x: union.midX - height * aspect / 2, y: union.midY - height * 0.6,
                                  width: height * aspect, height: height), inside: bounds)
        } else if now - lastFaceTime < 1.5, let goal {
            target = goal                                   // brief dropouts: hold the framing
        }

        if let goal {
            let moved = hypot(target.midX - goal.midX, target.midY - goal.midY) > 0.07 * goal.height
            let resized = abs(target.height - goal.height) > 0.10 * goal.height
            if moved || resized { self.goal = target }
        } else {
            goal = target
        }
        guard let goal else { return bounds }

        let dt = lastUpdate == 0 ? 0 : min(now - lastUpdate, 0.2)
        lastUpdate = now
        let tau = 1.3 - 1.05 * speed                        // seconds to cover ~63% of the way
        let alpha = current == nil ? 1 : CGFloat(1 - exp(-dt / tau))
        let from = current ?? (CGPoint(x: goal.midX, y: goal.midY), goal.height)
        let center = CGPoint(x: from.center.x + (goal.midX - from.center.x) * alpha,
                             y: from.center.y + (goal.midY - from.center.y) * alpha)
        let height = from.height + (goal.height - from.height) * alpha
        current = (center, height)
        return clamp(CGRect(x: center.x - height * aspect / 2, y: center.y - height / 2, width: height * aspect, height: height),
                     inside: bounds).integral.intersection(bounds)
    }

    private func clamp(_ rect: CGRect, inside bounds: CGRect) -> CGRect {
        var r = rect
        if r.width > bounds.width || r.height > bounds.height {
            let scale = min(bounds.width / r.width, bounds.height / r.height)
            r = CGRect(x: r.midX - r.width * scale / 2, y: r.midY - r.height * scale / 2, width: r.width * scale, height: r.height * scale)
        }
        r.origin.x = min(max(r.minX, bounds.minX), bounds.maxX - r.width)
        r.origin.y = min(max(r.minY, bounds.minY), bounds.maxY - r.height)
        return r
    }
}

/// Automatic exposure and white balance, measured on the camera picture before any user
/// adjustment and eased over time so changes are never abrupt.
final class AutoLight {
    private(set) var exposureEV: Double = 0
    private(set) var gains = SIMD3<Double>(1, 1, 1)
    private var lastUpdate: CFTimeInterval = 0
    private var frame = 0

    func reset() {
        exposureEV = 0
        gains = SIMD3(1, 1, 1)
        lastUpdate = 0
    }

    func update(image: CIImage, faces: [CGRect], exposure: Bool, whiteBalance: Bool, context: CIContext, now: CFTimeInterval) {
        if !exposure { exposureEV = 0 }
        if !whiteBalance { gains = SIMD3(1, 1, 1) }
        guard exposure || whiteBalance else { return }
        frame += 1
        guard frame % 2 == 0 else { return }               // measuring every other frame is plenty
        let dt = lastUpdate == 0 ? 1 : min(now - lastUpdate, 0.5)
        lastUpdate = now
        let extent = image.extent

        if exposure {
            let face = faces.first { $0.intersects(extent) }
            let region = face.map { $0.insetBy(dx: $0.width * 0.2, dy: $0.height * 0.2).intersection(extent) }
                ?? extent.insetBy(dx: extent.width * 0.2, dy: extent.height * 0.2)
            let average = Self.average(image, in: region, context: context)
            let luma = 0.2126 * average.x + 0.7152 * average.y + 0.0722 * average.z
            let target = face == nil ? 0.42 : 0.48
            let wanted = min(max(log2(target / max(luma, 0.02)) * 0.8, -1.2), 1.2)
            exposureEV += (wanted - exposureEV) * (1 - exp(-dt / 0.8))
        }
        if whiteBalance {
            let average = Self.average(image, in: extent, context: context)
            let mean = (average.x + average.y + average.z) / 3
            // Grey world, applied at half strength and within ±12%, so deliberately coloured
            // scenes (a blue backdrop, warm lamps) are only nudged, not neutralised.
            let raw = SIMD3(mean / max(average.x, 0.01), mean / max(average.y, 0.01), mean / max(average.z, 0.01))
            let wanted = simd_clamp(SIMD3(repeating: 1) + (raw - SIMD3(repeating: 1)) * 0.5, SIMD3(repeating: 0.88), SIMD3(repeating: 1.12))
            gains += (wanted - gains) * (1 - exp(-dt / 1.5))
        }
    }

    private static func average(_ image: CIImage, in region: CGRect, context: CIContext) -> SIMD3<Double> {
        guard !region.isEmpty else { return SIMD3(0.5, 0.5, 0.5) }
        let filter = CIFilter(name: "CIAreaAverage", parameters: [
            kCIInputImageKey: image, kCIInputExtentKey: CIVector(cgRect: region),
        ])
        guard let output = filter?.outputImage else { return SIMD3(0.5, 0.5, 0.5) }
        var pixel = [Float](repeating: 0, count: 4)
        context.render(output, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        return SIMD3(Double(pixel[0]), Double(pixel[1]), Double(pixel[2]))
    }
}
