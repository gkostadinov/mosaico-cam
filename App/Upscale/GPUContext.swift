import CoreImage
import CoreVideo
import Metal
import MetalPerformanceShaders
import VideoToolbox

/// Process-wide Metal, Core Image and CoreVideo objects shared by the filters and upscalers.
final class GPUContext: @unchecked Sendable {
    static let shared = GPUContext()

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let ciContext: CIContext
    private let textureCache: CVMetalTextureCache

    private init() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            fatalError("Metal is not available on this Mac")
        }
        self.device = device
        commandQueue = queue
        // No colour management: pixel values pass through unchanged, which keeps the
        // pipeline fast and makes every engine see exactly what the camera produced.
        ciContext = CIContext(mtlCommandQueue: queue, options: [
            .workingColorSpace: NSNull(),
            .outputColorSpace: NSNull(),
            .cacheIntermediates: false,
            .name: "MosaicoCam",
        ])
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        textureCache = cache!
    }

    /// Wraps a BGRA IOSurface-backed pixel buffer as a Metal texture without copying.
    func texture(for pixelBuffer: CVPixelBuffer, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]) -> MTLTexture? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let format: MTLPixelFormat
        switch CVPixelBufferGetPixelFormatType(pixelBuffer) {
        case kCVPixelFormatType_32BGRA: format = .bgra8Unorm
        case kCVPixelFormatType_64RGBAHalf: format = .rgba16Float
        default: return nil
        }
        var cvTexture: CVMetalTexture?
        let attributes = [kCVMetalTextureUsage: NSNumber(value: usage.rawValue)] as CFDictionary
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, attributes, format, width, height, 0, &cvTexture
        )
        guard status == kCVReturnSuccess, let cvTexture else { return nil }
        return CVMetalTextureGetTexture(cvTexture)
    }

    func flushTextureCache() {
        CVMetalTextureCacheFlush(textureCache, 0)
    }
}

/// A pool of IOSurface-backed pixel buffers of one size and format.
final class PixelBufferPool: @unchecked Sendable {
    let width: Int
    let height: Int
    let pixelFormat: OSType
    private let pool: CVPixelBufferPool

    init?(width: Int, height: Int, pixelFormat: OSType = kCVPixelFormatType_32BGRA, extraAttributes: [CFString: Any] = [:]) {
        self.width = width
        self.height = height
        self.pixelFormat = pixelFormat
        var attributes: [CFString: Any] = [
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: pixelFormat,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        attributes.merge(extraAttributes) { _, new in new }
        var pool: CVPixelBufferPool?
        let poolAttributes = [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes, attributes as CFDictionary, &pool) == kCVReturnSuccess,
              let pool else { return nil }
        self.pool = pool
    }

    func make() -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        if let buffer {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        }
        return buffer
    }
}

/// GPU resampling between arbitrary sizes (Lanczos), used to finish an upscale at the exact output size.
final class LanczosResizer {
    private let scaler: MPSImageLanczosScale

    init(device: MTLDevice = GPUContext.shared.device) {
        scaler = MPSImageLanczosScale(device: device)
    }

    func encode(from source: MTLTexture, to destination: MTLTexture, commandBuffer: MTLCommandBuffer) {
        var transform = MPSScaleTransform(
            scaleX: Double(destination.width) / Double(source.width),
            scaleY: Double(destination.height) / Double(source.height),
            translateX: 0,
            translateY: 0
        )
        withUnsafePointer(to: &transform) { pointer in
            scaler.scaleTransform = pointer
            scaler.encode(commandBuffer: commandBuffer, sourceTexture: source, destinationTexture: destination)
            scaler.scaleTransform = nil
        }
    }
}

/// Hardware pixel format conversion and scaling (VideoToolbox).
final class PixelTransfer {
    private let session: VTPixelTransferSession

    init?(realTime: Bool = true) {
        var session: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &session)
        guard let session else { return nil }
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_RealTime, value: realTime ? kCFBooleanTrue : kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationTransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        self.session = session
    }

    @discardableResult
    func transfer(_ source: CVPixelBuffer, to destination: CVPixelBuffer) -> Bool {
        VTPixelTransferSessionTransferImage(session, from: source, to: destination) == noErr
    }
}
