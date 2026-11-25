import CoreImage
import CoreVideo
import Vision

/// Person segmentation for background blur (Vision, runs on the Neural Engine).
final class PersonSegmenter {
    private let request: VNGeneratePersonSegmentationRequest
    private let handler = VNSequenceRequestHandler()

    init(quality: VNGeneratePersonSegmentationRequest.QualityLevel = .balanced) {
        request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = quality
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
    }

    /// Returns a mask (white = person) scaled to the camera frame's size, or nil on failure.
    func mask(for pixelBuffer: CVPixelBuffer) -> CIImage? {
        do {
            try handler.perform([request], on: pixelBuffer, orientation: .up)
        } catch {
            return nil
        }
        guard let maskBuffer = request.results?.first?.pixelBuffer else { return nil }
        let mask = CIImage(cvPixelBuffer: maskBuffer)
        let sx = CGFloat(CVPixelBufferGetWidth(pixelBuffer)) / mask.extent.width
        let sy = CGFloat(CVPixelBufferGetHeight(pixelBuffer)) / mask.extent.height
        return mask.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
    }
}
