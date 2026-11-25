import CoreGraphics
import CoreMedia
import CoreVideo
import Metal
import MetalFX

/// One MetalFX spatial scaling step between two fixed sizes. Reused by other engines
/// to finish their upscale at the output size.
final class MetalFXStage {
    let inputSize: CGSize
    let outputSize: CGSize
    private let scaler: MTLFXSpatialScaler
    private let intermediate: MTLTexture

    init(inputSize: CGSize, outputSize: CGSize, device: MTLDevice = GPUContext.shared.device) throws {
        guard MTLFXSpatialScalerDescriptor.supportsDevice(device) else {
            throw UpscaleError.unsupported("MetalFX spatial scaling is not supported on this GPU")
        }
        let descriptor = MTLFXSpatialScalerDescriptor()
        descriptor.inputWidth = Int(inputSize.width)
        descriptor.inputHeight = Int(inputSize.height)
        descriptor.outputWidth = Int(outputSize.width)
        descriptor.outputHeight = Int(outputSize.height)
        descriptor.colorTextureFormat = .bgra8Unorm
        descriptor.outputTextureFormat = .bgra8Unorm
        descriptor.colorProcessingMode = .perceptual
        guard let scaler = descriptor.makeSpatialScaler(device: device) else {
            throw UpscaleError.setupFailed("Could not create a MetalFX scaler for \(Int(inputSize.width))×\(Int(inputSize.height)) → \(Int(outputSize.width))×\(Int(outputSize.height))")
        }
        scaler.inputContentWidth = Int(inputSize.width)
        scaler.inputContentHeight = Int(inputSize.height)

        let textureDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: Int(outputSize.width),
            height: Int(outputSize.height),
            mipmapped: false
        )
        textureDescriptor.usage = scaler.outputTextureUsage
        textureDescriptor.storageMode = .private
        guard let intermediate = device.makeTexture(descriptor: textureDescriptor) else {
            throw UpscaleError.setupFailed("Could not allocate the MetalFX output texture")
        }
        self.scaler = scaler
        self.intermediate = intermediate
        self.inputSize = inputSize
        self.outputSize = outputSize
    }

    /// Encodes scaling `source` into `destination` (which must be `outputSize`).
    func encode(from source: MTLTexture, to destination: MTLTexture, commandBuffer: MTLCommandBuffer) {
        scaler.colorTexture = source
        scaler.outputTexture = intermediate
        scaler.encode(commandBuffer: commandBuffer)
        if let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.copy(from: intermediate, to: destination)
            blit.endEncoding()
        }
    }
}

/// MetalFX spatial upscaling straight from the filtered camera frame to the output size.
final class MetalFXUpscaler: Upscaler {
    let kind = UpscaleEngineKind.metalFX
    let inputSize: CGSize
    let outputSize: CGSize
    private let stages: [MetalFXStage]
    private let intermediates: [MTLTexture]

    /// MetalFX is tuned for up to about 2x per pass, so larger factors run as two passes.
    init(inputSize: CGSize, outputSize: CGSize) throws {
        self.inputSize = inputSize
        self.outputSize = outputSize
        let factor = outputSize.height / inputSize.height
        if factor > 2.01 {
            let middle = CGSize(width: (inputSize.width * 2).rounded(), height: (inputSize.height * 2).rounded())
            stages = [try MetalFXStage(inputSize: inputSize, outputSize: middle),
                      try MetalFXStage(inputSize: middle, outputSize: outputSize)]
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: Int(middle.width), height: Int(middle.height), mipmapped: false
            )
            descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
            descriptor.storageMode = .private
            guard let texture = GPUContext.shared.device.makeTexture(descriptor: descriptor) else {
                throw UpscaleError.setupFailed("Could not allocate the MetalFX intermediate texture")
            }
            intermediates = [texture]
        } else {
            stages = [try MetalFXStage(inputSize: inputSize, outputSize: outputSize)]
            intermediates = []
        }
    }

    var summary: String {
        "MetalFX \(Int(inputSize.width))×\(Int(inputSize.height)) → \(Int(outputSize.width))×\(Int(outputSize.height))"
            + (stages.count > 1 ? " (2 passes)" : "")
    }

    func upscale(_ input: CVPixelBuffer, into output: CVPixelBuffer, time: CMTime) throws {
        let gpu = GPUContext.shared
        guard let source = gpu.texture(for: input), let destination = gpu.texture(for: output),
              let commandBuffer = gpu.commandQueue.makeCommandBuffer() else {
            throw UpscaleError.processingFailed("Could not wrap frames as Metal textures")
        }
        if stages.count == 1 {
            stages[0].encode(from: source, to: destination, commandBuffer: commandBuffer)
        } else {
            stages[0].encode(from: source, to: intermediates[0], commandBuffer: commandBuffer)
            stages[1].encode(from: intermediates[0], to: destination, commandBuffer: commandBuffer)
        }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
    }
}
