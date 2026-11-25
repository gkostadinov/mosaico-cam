import CoreGraphics
import CoreImage
import CoreML
import CoreMedia
import CoreVideo
import Foundation

/// A super-resolution network converted with scripts/convert_models.py: one fixed-size RGB
/// image input named "input" and one image output named "output". The model's output is
/// resampled (Lanczos) to the exact output size.
final class CoreMLUpscaler: Upscaler {
    let kind = UpscaleEngineKind.coreML
    let inputSize: CGSize
    let outputSize: CGSize
    let modelOutputSize: CGSize
    let modelName: String
    let computeUnits: ComputeUnitsChoice
    private let model: MLModel
    private let outputPool: PixelBufferPool?
    private let resizer = LanczosResizer()

    init(modelURL: URL, outputSize: CGSize, computeUnits: ComputeUnitsChoice) throws {
        let configuration = MLModelConfiguration()
        switch computeUnits {
        case .all: configuration.computeUnits = .all
        case .neuralEngine: configuration.computeUnits = .cpuAndNeuralEngine
        case .gpu: configuration.computeUnits = .cpuAndGPU
        }
        configuration.allowLowPrecisionAccumulationOnGPU = true
        let compiled = try ModelCatalog.compiledURL(for: modelURL)
        do {
            model = try MLModel(contentsOf: compiled, configuration: configuration)
        } catch {
            throw UpscaleError.setupFailed("Could not load \(modelURL.lastPathComponent): \(error.localizedDescription)")
        }
        guard let input = model.modelDescription.inputDescriptionsByName["input"]?.imageConstraint,
              let output = model.modelDescription.outputDescriptionsByName["output"]?.imageConstraint else {
            throw UpscaleError.setupFailed("\(modelURL.lastPathComponent) needs an image input “input” and image output “output”")
        }
        inputSize = CGSize(width: input.pixelsWide, height: input.pixelsHigh)
        modelOutputSize = CGSize(width: output.pixelsWide, height: output.pixelsHigh)
        self.outputSize = outputSize
        self.computeUnits = computeUnits
        modelName = ModelCatalog.displayName(for: modelURL)
        // Let Core ML write straight into an IOSurface buffer we can hand to Metal.
        outputPool = output.pixelFormatType == kCVPixelFormatType_32BGRA
            ? PixelBufferPool(width: output.pixelsWide, height: output.pixelsHigh)
            : nil
    }

    var summary: String {
        "\(modelName) \(Int(inputSize.width))×\(Int(inputSize.height)) → \(Int(modelOutputSize.width))×\(Int(modelOutputSize.height))"
            + (modelOutputSize != outputSize ? " + Lanczos → \(Int(outputSize.width))×\(Int(outputSize.height))" : "")
            + " on \(computeUnits.title)"
    }

    func upscale(_ input: CVPixelBuffer, into output: CVPixelBuffer, time: CMTime) throws {
        let features = try MLDictionaryFeatureProvider(dictionary: ["input": MLFeatureValue(pixelBuffer: input)])
        let options = MLPredictionOptions()
        if let backing = outputPool?.make() {
            options.outputBackings = ["output": backing]
        }
        let result: MLFeatureProvider
        do {
            result = try model.prediction(from: features, options: options)
        } catch {
            throw UpscaleError.processingFailed("Core ML prediction failed: \(error.localizedDescription)")
        }
        guard let upscaled = result.featureValue(for: "output")?.imageBufferValue else {
            throw UpscaleError.processingFailed("The model returned no image")
        }
        let gpu = GPUContext.shared
        if let source = gpu.texture(for: upscaled), let destination = gpu.texture(for: output),
           let commandBuffer = gpu.commandQueue.makeCommandBuffer() {
            if modelOutputSize == outputSize, let blit = commandBuffer.makeBlitCommandEncoder() {
                blit.copy(from: source, to: destination)
                blit.endEncoding()
            } else {
                resizer.encode(from: source, to: destination, commandBuffer: commandBuffer)
            }
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
        } else {
            // Model produced a non-BGRA buffer: let Core Image convert and resample it.
            let image = CIImage(cvPixelBuffer: upscaled)
            let scaled = image.applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: outputSize.height / image.extent.height,
                kCIInputAspectRatioKey: (outputSize.width / image.extent.width) / (outputSize.height / image.extent.height),
            ])
            gpu.ciContext.render(scaled, to: output, bounds: CGRect(origin: .zero, size: outputSize), colorSpace: nil)
        }
    }
}

/// Finds converted super-resolution models in the app bundle and in
/// ~/Library/Application Support/MosaicoCam/Models.
enum ModelCatalog {
    struct Entry: Identifiable, Hashable, Sendable {
        let url: URL
        let name: String
        let family: String
        let inputSize: CGSize
        var id: String { url.path }
    }

    static var userModelsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("MosaicoCam/Models", isDirectory: true)
    }

    static func discover(extraDirectories: [URL] = []) -> [Entry] {
        var directories = [userModelsDirectory] + extraDirectories
        if let resources = Bundle.main.resourceURL { directories.insert(resources, at: 0) }
        var seen = Set<String>()
        var entries: [Entry] = []
        for directory in directories {
            guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { continue }
            for url in items where ["mlmodelc", "mlpackage"].contains(url.pathExtension) {
                let base = url.deletingPathExtension().lastPathComponent
                guard !seen.contains(base), let entry = parse(url) else { continue }
                seen.insert(base)
                entries.append(entry)
            }
        }
        return entries.sorted { ($0.family, $0.inputSize.height) < ($1.family, $1.inputSize.height) }
    }

    /// File names follow "<family>-<width>x<height>", e.g. "spanv2-x4-640x360".
    static func parse(_ url: URL) -> Entry? {
        let base = url.deletingPathExtension().lastPathComponent
        guard let dash = base.lastIndex(of: "-") else { return nil }
        let family = String(base[..<dash])
        let dims = base[base.index(after: dash)...].split(separator: "x").compactMap { Int($0) }
        guard dims.count == 2 else { return nil }
        return Entry(url: url, name: displayName(for: url), family: family, inputSize: CGSize(width: dims[0], height: dims[1]))
    }

    static func displayName(for url: URL) -> String {
        let base = url.deletingPathExtension().lastPathComponent
        let family = base.split(separator: "-").dropLast().joined(separator: "-")
        let pretty: String
        switch family {
        case "realesrgan-x4v3": pretty = "Real-ESRGAN x4v3"
        case "spanv2-x4": pretty = "SPANV2 x4"
        case "rt4ksr-x3": pretty = "RT4KSR x3"
        default: pretty = family.isEmpty ? base : family
        }
        return pretty
    }

    /// Returns a compiled .mlmodelc, compiling (and caching) an .mlpackage when needed.
    static func compiledURL(for url: URL) throws -> URL {
        if url.pathExtension == "mlmodelc" { return url }
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MosaicoCam/CompiledModels", isDirectory: true)
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        let destination = cache.appendingPathComponent("\(url.deletingPathExtension().lastPathComponent)-\(Int(modified)).mlmodelc")
        if FileManager.default.fileExists(atPath: destination.path) { return destination }
        do {
            let compiled = try MLModel.compileModel(at: url)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: compiled, to: destination)
            return destination
        } catch {
            throw UpscaleError.setupFailed("Could not compile \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }
}
