import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import Metal
import VideoToolbox

/// Builds a pixel buffer pool for a VideoToolbox frame processor from the attributes the
/// processor asks for, at a given size and (when the processor accepts it) BGRA.
private func makeProcessorPool(_ required: [String: Any], size: CGSize, preferred: OSType) -> (PixelBufferPool, OSType)? {
    var formats: [OSType] = []
    if let list = required[kCVPixelBufferPixelFormatTypeKey as String] as? [NSNumber] {
        formats = list.map { $0.uint32Value }
    } else if let single = required[kCVPixelBufferPixelFormatTypeKey as String] as? NSNumber {
        formats = [single.uint32Value]
    }
    let format = formats.contains(preferred) ? preferred : (formats.first ?? preferred)
    var extra: [CFString: Any] = [:]
    for (key, value) in required where key != kCVPixelBufferPixelFormatTypeKey as String
        && key != kCVPixelBufferWidthKey as String && key != kCVPixelBufferHeightKey as String {
        extra[key as CFString] = value
    }
    guard let pool = PixelBufferPool(width: Int(size.width), height: Int(size.height), pixelFormat: format, extraAttributes: extra) else {
        return nil
    }
    return (pool, format)
}

private func fourCC(_ value: OSType) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8((value >> $0) & 0xFF) }
    return String(bytes: bytes, encoding: .ascii) ?? "\(value)"
}

/// Apple's ML low-latency super-resolution (VideoToolbox VTFrameProcessor, macOS 26+),
/// designed for video calls. On this generation of hardware it outputs at most 1920×1080,
/// so a MetalFX pass finishes the upscale to the output size.
final class VTLowLatencyUpscaler: Upscaler {
    let kind = UpscaleEngineKind.appleLowLatency
    let inputSize: CGSize
    let outputSize: CGSize
    let factor: Float
    private let processor = VTFrameProcessor()
    private let srSize: CGSize
    private let inputFormat: OSType
    private let inputPool: PixelBufferPool?
    private let srPool: PixelBufferPool
    private let srFormat: OSType
    private let toBGRA: PixelTransfer?
    private let bgraPool: PixelBufferPool?
    private let inputTransfer: PixelTransfer?
    private let finisher: MetalFXStage?
    private let resizer = LanczosResizer()

    init(factor: Float, outputSize: CGSize) throws {
        guard VTLowLatencySuperResolutionScalerConfiguration.isSupported else {
            throw UpscaleError.unsupported("Apple low-latency super-resolution is not supported on this Mac")
        }
        // Pick the largest 16:9 input whose upscaled size fits the processor's limits.
        let candidates = [1280, 960, 640, 480, 320]
        var chosen: CGSize?
        for width in candidates {
            let size = CGSize(width: width, height: width * 9 / 16)
            let factors = VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: Int(size.width), frameHeight: Int(size.height))
            if factors.contains(factor) {
                chosen = size
                break
            }
        }
        guard let input = chosen else {
            throw UpscaleError.unsupported("Apple low-latency super-resolution does not support a \(factor)x scale factor")
        }
        inputSize = input
        self.outputSize = outputSize
        self.factor = factor
        srSize = CGSize(width: (input.width * CGFloat(factor)).rounded(), height: (input.height * CGFloat(factor)).rounded())

        let configuration = VTLowLatencySuperResolutionScalerConfiguration(
            frameWidth: Int(input.width), frameHeight: Int(input.height), scaleFactor: factor
        )
        do {
            try processor.startSession(configuration: configuration)
        } catch {
            throw UpscaleError.setupFailed("Could not start Apple low-latency super-resolution: \(error.localizedDescription)")
        }

        guard let (srPool, srFormat) = makeProcessorPool(configuration.destinationPixelBufferAttributes, size: srSize, preferred: kCVPixelFormatType_32BGRA),
              let (sourcePool, sourceFormat) = makeProcessorPool(configuration.sourcePixelBufferAttributes, size: input, preferred: kCVPixelFormatType_32BGRA) else {
            throw UpscaleError.setupFailed("Could not allocate frames for Apple low-latency super-resolution")
        }
        self.srPool = srPool
        self.srFormat = srFormat
        inputFormat = sourceFormat
        if sourceFormat == kCVPixelFormatType_32BGRA {
            inputPool = nil
            inputTransfer = nil
        } else {
            inputPool = sourcePool
            inputTransfer = PixelTransfer()
        }
        if srFormat == kCVPixelFormatType_32BGRA {
            toBGRA = nil
            bgraPool = nil
        } else {
            toBGRA = PixelTransfer()
            bgraPool = PixelBufferPool(width: Int(srSize.width), height: Int(srSize.height))
        }
        if outputSize.width > srSize.width {
            finisher = try MetalFXStage(inputSize: srSize, outputSize: outputSize)
        } else {
            finisher = nil
        }
    }

    deinit { processor.endSession() }

    var summary: String {
        "Apple ML low-latency \(factor)x \(Int(inputSize.width))×\(Int(inputSize.height)) → \(Int(srSize.width))×\(Int(srSize.height))"
            + (finisher != nil ? " + MetalFX → \(Int(outputSize.width))×\(Int(outputSize.height))" : "")
            + (inputFormat != kCVPixelFormatType_32BGRA || srFormat != kCVPixelFormatType_32BGRA ? " [\(fourCC(inputFormat))→\(fourCC(srFormat))]" : "")
    }

    func upscale(_ input: CVPixelBuffer, into output: CVPixelBuffer, time: CMTime) throws {
        var source = input
        if let inputPool, let inputTransfer {
            guard let converted = inputPool.make(), inputTransfer.transfer(input, to: converted) else {
                throw UpscaleError.processingFailed("Could not convert the frame for super-resolution")
            }
            source = converted
        }
        guard let srBuffer = srPool.make(),
              let sourceFrame = VTFrameProcessorFrame(buffer: source, presentationTimeStamp: time),
              let destinationFrame = VTFrameProcessorFrame(buffer: srBuffer, presentationTimeStamp: time) else {
            throw UpscaleError.processingFailed("Could not prepare super-resolution frames")
        }
        let parameters = VTLowLatencySuperResolutionScalerParameters(sourceFrame: sourceFrame, destinationFrame: destinationFrame)
        let gpu = GPUContext.shared

        if srFormat == kCVPixelFormatType_32BGRA {
            // Everything on one Metal command buffer: ML upscale, then MetalFX / Lanczos to the output.
            guard let commandBuffer = gpu.commandQueue.makeCommandBuffer(),
                  let srTexture = gpu.texture(for: srBuffer), let destination = gpu.texture(for: output) else {
                throw UpscaleError.processingFailed("Could not wrap frames as Metal textures")
            }
            processor.process(with: commandBuffer, parameters: parameters)
            if let finisher {
                finisher.encode(from: srTexture, to: destination, commandBuffer: commandBuffer)
            } else {
                resizer.encode(from: srTexture, to: destination, commandBuffer: commandBuffer)
            }
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            if let error = commandBuffer.error {
                throw UpscaleError.processingFailed("Super-resolution failed: \(error.localizedDescription)")
            }
            return
        }

        try runSynchronously(processor, parameters)
        guard let bgraPool, let toBGRA, let bgra = bgraPool.make(), toBGRA.transfer(srBuffer, to: bgra) else {
            throw UpscaleError.processingFailed("Could not convert the super-resolved frame")
        }
        guard let commandBuffer = gpu.commandQueue.makeCommandBuffer(),
              let srTexture = gpu.texture(for: bgra), let destination = gpu.texture(for: output) else {
            throw UpscaleError.processingFailed("Could not wrap frames as Metal textures")
        }
        if let finisher {
            finisher.encode(from: srTexture, to: destination, commandBuffer: commandBuffer)
        } else {
            resizer.encode(from: srTexture, to: destination, commandBuffer: commandBuffer)
        }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
    }
}

/// Apple's ML 4x super-resolution (VideoToolbox VTFrameProcessor, macOS 26+). Uses the previous
/// frame and output for temporal stability. Its ML model may need a one-time system download.
final class VTSuperResolutionUpscaler: Upscaler {
    let kind = UpscaleEngineKind.appleSuperResolution
    let inputSize: CGSize
    let outputSize: CGSize
    private let processor = VTFrameProcessor()
    private let configuration: VTSuperResolutionScalerConfiguration
    private let srSize: CGSize
    private let srPool: PixelBufferPool
    private let srFormat: OSType
    private let sourceFormat: OSType
    private let inputPool: PixelBufferPool?
    private let inputTransfer: PixelTransfer?
    private let toBGRA: PixelTransfer?
    private let bgraPool: PixelBufferPool?
    private let resizer = LanczosResizer()
    private var previousSource: VTFrameProcessorFrame?
    private var previousOutput: VTFrameProcessorFrame?

    static var isSupported: Bool { VTSuperResolutionScalerConfiguration.isSupported }

    /// Model availability for a given source size, without starting a session.
    static func modelStatus(inputHeight: Int) -> VTSuperResolutionScalerConfiguration.ModelStatus? {
        let size = UpscalerFactory.fitting16x9(height: inputHeight, within: CGSize(width: 1920, height: 1080))
        return VTSuperResolutionScalerConfiguration(
            frameWidth: Int(size.width), frameHeight: Int(size.height), scaleFactor: 4,
            inputType: .video, usePrecomputedFlow: false, qualityPrioritization: .normal,
            revision: VTSuperResolutionScalerConfiguration.defaultRevision
        )?.configurationModelStatus
    }

    /// Asks the system to download the ML model (a one-time download managed by macOS).
    static func downloadModel(inputHeight: Int, completion: @escaping @Sendable (Error?) -> Void) {
        let size = UpscalerFactory.fitting16x9(height: inputHeight, within: CGSize(width: 1920, height: 1080))
        guard let configuration = VTSuperResolutionScalerConfiguration(
            frameWidth: Int(size.width), frameHeight: Int(size.height), scaleFactor: 4,
            inputType: .video, usePrecomputedFlow: false, qualityPrioritization: .normal,
            revision: VTSuperResolutionScalerConfiguration.defaultRevision
        ) else {
            completion(UpscaleError.unsupported("Apple super-resolution does not support this size"))
            return
        }
        configuration.downloadConfigurationModel(completionHandler: completion)
    }

    init(inputHeight: Int, outputSize: CGSize) throws {
        guard VTSuperResolutionScalerConfiguration.isSupported else {
            throw UpscaleError.unsupported("Apple super-resolution is not supported on this Mac")
        }
        let input = UpscalerFactory.fitting16x9(height: inputHeight, within: CGSize(width: 1920, height: 1080))
        inputSize = input
        self.outputSize = outputSize
        srSize = CGSize(width: input.width * 4, height: input.height * 4)
        guard let configuration = VTSuperResolutionScalerConfiguration(
            frameWidth: Int(input.width), frameHeight: Int(input.height), scaleFactor: 4,
            inputType: .video, usePrecomputedFlow: false, qualityPrioritization: .normal,
            revision: VTSuperResolutionScalerConfiguration.defaultRevision
        ) else {
            throw UpscaleError.unsupported("Apple super-resolution does not support \(Int(input.width))×\(Int(input.height))")
        }
        self.configuration = configuration
        switch configuration.configurationModelStatus {
        case .ready:
            break
        case .downloading:
            throw UpscaleError.setupFailed("Apple super-resolution model is downloading (\(Int(configuration.configurationModelPercentageAvailable * 100))%)")
        default:
            throw UpscaleError.setupFailed("Apple super-resolution model is not downloaded yet. Use “Download Apple model”.")
        }
        do {
            try processor.startSession(configuration: configuration)
        } catch {
            throw UpscaleError.setupFailed("Could not start Apple super-resolution: \(error.localizedDescription)")
        }
        guard let (srPool, srFormat) = makeProcessorPool(configuration.destinationPixelBufferAttributes, size: srSize, preferred: kCVPixelFormatType_32BGRA),
              let (sourcePool, sourceFormat) = makeProcessorPool(configuration.sourcePixelBufferAttributes, size: input, preferred: kCVPixelFormatType_32BGRA) else {
            throw UpscaleError.setupFailed("Could not allocate frames for Apple super-resolution")
        }
        self.srPool = srPool
        self.srFormat = srFormat
        self.sourceFormat = sourceFormat
        if sourceFormat == kCVPixelFormatType_32BGRA {
            inputPool = nil
            inputTransfer = nil
        } else {
            inputPool = sourcePool
            inputTransfer = PixelTransfer()
        }
        if srFormat == kCVPixelFormatType_32BGRA {
            toBGRA = nil
            bgraPool = nil
        } else {
            toBGRA = PixelTransfer()
            bgraPool = PixelBufferPool(width: Int(srSize.width), height: Int(srSize.height))
        }
    }

    deinit { processor.endSession() }

    var summary: String {
        "Apple ML 4x \(Int(inputSize.width))×\(Int(inputSize.height)) → \(Int(srSize.width))×\(Int(srSize.height))"
            + (srSize != outputSize ? " + Lanczos → \(Int(outputSize.width))×\(Int(outputSize.height))" : "")
            + " [\(fourCC(sourceFormat))→\(fourCC(srFormat))]"
    }

    func upscale(_ input: CVPixelBuffer, into output: CVPixelBuffer, time: CMTime) throws {
        var source = input
        if let inputPool, let inputTransfer {
            guard let converted = inputPool.make(), inputTransfer.transfer(input, to: converted) else {
                throw UpscaleError.processingFailed("Could not convert the frame for super-resolution")
            }
            source = converted
        }
        guard let srBuffer = srPool.make(),
              let sourceFrame = VTFrameProcessorFrame(buffer: source, presentationTimeStamp: time),
              let destinationFrame = VTFrameProcessorFrame(buffer: srBuffer, presentationTimeStamp: time) else {
            throw UpscaleError.processingFailed("Could not prepare super-resolution frames")
        }
        let sequential = previousSource != nil && previousOutput != nil
        guard let parameters = VTSuperResolutionScalerParameters(
            sourceFrame: sourceFrame,
            previousFrame: sequential ? previousSource : nil,
            previousOutputFrame: sequential ? previousOutput : nil,
            opticalFlow: nil,
            submissionMode: sequential ? .sequential : .random,
            destinationFrame: destinationFrame
        ) else {
            throw UpscaleError.processingFailed("Invalid super-resolution parameters")
        }
        try runSynchronously(processor, parameters)
        let gpu = GPUContext.shared
        if srFormat == kCVPixelFormatType_32BGRA {
            guard let commandBuffer = gpu.commandQueue.makeCommandBuffer(),
                  let srTexture = gpu.texture(for: srBuffer), let destination = gpu.texture(for: output) else {
                throw UpscaleError.processingFailed("Could not wrap frames as Metal textures")
            }
            if srSize == outputSize, let blit = commandBuffer.makeBlitCommandEncoder() {
                blit.copy(from: srTexture, to: destination)
                blit.endEncoding()
            } else {
                resizer.encode(from: srTexture, to: destination, commandBuffer: commandBuffer)
            }
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
        } else {
            // On macOS 27.2 the scaler works in 64-bit half-float RGBA and leaves NaN in the
            // alpha channel, which turns into black after a plain format conversion. Core Image
            // forces alpha to 1, converts to BGRA and resamples in one pass.
            var image = CIImage(cvPixelBuffer: srBuffer).settingAlphaOne(in: CGRect(origin: .zero, size: srSize))
            if srSize != outputSize {
                image = image.applyingFilter("CILanczosScaleTransform", parameters: [
                    kCIInputScaleKey: outputSize.height / srSize.height,
                    kCIInputAspectRatioKey: (outputSize.width / srSize.width) / (outputSize.height / srSize.height),
                ])
            }
            gpu.ciContext.render(image, to: output, bounds: CGRect(origin: .zero, size: outputSize), colorSpace: nil)
        }
        previousSource = sourceFrame
        previousOutput = destinationFrame
    }
}

/// Runs a frame processor request and waits for it on the calling (non-main) thread.
private func runSynchronously(_ processor: VTFrameProcessor, _ parameters: any VTFrameProcessorParameters) throws {
    let semaphore = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var failure: Error?
    processor.process(parameters: parameters) { _, error in
        failure = error
        semaphore.signal()
    }
    semaphore.wait()
    if let failure {
        throw UpscaleError.processingFailed("Super-resolution failed: \(failure.localizedDescription)")
    }
}
