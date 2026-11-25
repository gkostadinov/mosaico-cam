import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation

/// The super-resolution engines the app can use, from fastest to highest quality.
enum UpscaleEngineKind: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Plain GPU Lanczos resampling. No detail is added.
    case lanczos
    /// MetalFX spatial upscaler (edge-adaptive, very fast).
    case metalFX
    /// Apple's ML low-latency super-resolution (VideoToolbox, macOS 26+), then MetalFX to the output size.
    case appleLowLatency
    /// A neural network converted to Core ML (RT4KSR, SPANV2, Real-ESRGAN), on the GPU or Neural Engine.
    case coreML
    /// Apple's ML 4x super-resolution with temporal (multi-frame) processing (VideoToolbox, macOS 26+).
    /// Built for offline video editing: about 6 fps here.
    case appleSuperResolution

    var id: String { rawValue }

    var title: String {
        switch self {
        case .lanczos: "Off (Lanczos resize)"
        case .metalFX: "Fast: MetalFX"
        case .appleLowLatency: "Apple ML low-latency"
        case .coreML: "Neural network (Core ML)"
        case .appleSuperResolution: "Apple ML 4x (slow, ~6 fps)"
        }
    }
}

enum UpscaleError: LocalizedError {
    case unsupported(String)
    case setupFailed(String)
    case processingFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let message), .setupFailed(let message), .processingFailed(let message):
            message
        }
    }
}

/// Upscales one BGRA frame to the final output size.
protocol Upscaler: AnyObject {
    var kind: UpscaleEngineKind { get }
    /// Short human-readable description, e.g. "Real-ESRGAN x4 640×360 → 2560×1440 + Lanczos".
    var summary: String { get }
    /// The input frame size this engine was configured for (BGRA).
    var inputSize: CGSize { get }
    /// The output frame size (BGRA).
    var outputSize: CGSize { get }
    /// Upscales `input` into `output`. Both are IOSurface-backed BGRA buffers of `inputSize` and `outputSize`.
    func upscale(_ input: CVPixelBuffer, into output: CVPixelBuffer, time: CMTime) throws
}

/// Settings that decide which engine is built and how.
struct UpscaleConfiguration: Equatable, Sendable {
    var engine: UpscaleEngineKind
    var outputSize: CGSize
    /// For `.appleLowLatency`: the source scale factor (1.5, 2 or 4). For other engines: ignored.
    var lowLatencyFactor: Float = 1.5
    /// For `.appleSuperResolution`: source height (540 for exact 4K, 720 for more detail then downscale).
    var appleSRInputHeight: Int = 540
    /// For `.coreML`: the compiled model to use.
    var modelURL: URL?
    var computeUnits: ComputeUnitsChoice = .gpu
}

enum ComputeUnitsChoice: String, CaseIterable, Identifiable, Codable, Sendable {
    case all, neuralEngine, gpu
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: "Automatic (Core ML decides)"
        case .neuralEngine: "Neural Engine"
        case .gpu: "GPU (fastest on M3 Max)"
        }
    }
}

enum UpscalerFactory {
    static func make(_ configuration: UpscaleConfiguration) throws -> Upscaler {
        let output = configuration.outputSize
        switch configuration.engine {
        case .lanczos:
            return try LanczosUpscaler(outputSize: output, inputSize: fitting16x9(height: 720, within: output))
        case .metalFX:
            return try MetalFXUpscaler(inputSize: fitting16x9(height: 720, within: output), outputSize: output)
        case .appleLowLatency:
            return try VTLowLatencyUpscaler(factor: configuration.lowLatencyFactor, outputSize: output)
        case .appleSuperResolution:
            return try VTSuperResolutionUpscaler(inputHeight: configuration.appleSRInputHeight, outputSize: output)
        case .coreML:
            guard let url = configuration.modelURL else {
                throw UpscaleError.setupFailed("No Core ML model is installed. See README → Model conversion.")
            }
            return try CoreMLUpscaler(modelURL: url, outputSize: output, computeUnits: configuration.computeUnits)
        }
    }

    /// A 16:9 size with the given height, but never larger than `limit`.
    static func fitting16x9(height: Int, within limit: CGSize) -> CGSize {
        let h = min(CGFloat(height), limit.height)
        return CGSize(width: (h * 16 / 9).rounded(), height: h)
    }
}

/// Baseline: GPU Lanczos resampling only.
final class LanczosUpscaler: Upscaler {
    let kind = UpscaleEngineKind.lanczos
    let inputSize: CGSize
    let outputSize: CGSize
    private let resizer = LanczosResizer()

    init(outputSize: CGSize, inputSize: CGSize) throws {
        self.inputSize = inputSize
        self.outputSize = outputSize
    }

    var summary: String { "Lanczos \(Int(inputSize.width))×\(Int(inputSize.height)) → \(Int(outputSize.width))×\(Int(outputSize.height))" }

    func upscale(_ input: CVPixelBuffer, into output: CVPixelBuffer, time: CMTime) throws {
        let gpu = GPUContext.shared
        guard let source = gpu.texture(for: input), let destination = gpu.texture(for: output),
              let commandBuffer = gpu.commandQueue.makeCommandBuffer() else {
            throw UpscaleError.processingFailed("Could not wrap frames as Metal textures")
        }
        resizer.encode(from: source, to: destination, commandBuffer: commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
    }
}
