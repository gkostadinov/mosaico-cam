// mosaico-bench: measures the MosaicoCam pipeline (filters → super-resolution → post → NV12)
// on still frames, for every engine, at the camera's two input sizes. It runs the same
// FrameProcessor code as the app, synchronously, so the numbers are the per-frame cost the
// app pays. No camera is needed.
//
//   mosaico-bench [--image photo.png] [--frames 60] [--warmup 10] [--models DIR]
//                 [--output-height 2160] [--only TEXT] [--json results.json] [--save DIR]
//                 [--blur]

import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore
import VideoToolbox

struct Options {
    var image: URL?
    var frames = 60
    var warmup = 10
    var modelsDirectory: URL?
    var outputHeight = 2160
    var only: [String] = []
    var json: URL?
    var save: URL?
    var blur = false
    var testPattern = false
    var enhance = false
    var frameGeneration = false
    var frameGenerationLive: Double?
    var fakeFace = false
    var overrides: [String] = []
    var background: FilterSettings.BackgroundMode?
    var cameras: [CGSize] = [CGSize(width: 1280, height: 720), CGSize(width: 640, height: 480)]
}

func parseOptions() -> Options {
    var options = Options()
    var args = CommandLine.arguments.dropFirst().makeIterator()
    while let arg = args.next() {
        switch arg {
        case "--image": options.image = args.next().map { URL(fileURLWithPath: $0) }
        case "--frames": options.frames = Int(args.next() ?? "") ?? options.frames
        case "--warmup": options.warmup = Int(args.next() ?? "") ?? options.warmup
        case "--models": options.modelsDirectory = args.next().map { URL(fileURLWithPath: $0, isDirectory: true) }
        case "--output-height": options.outputHeight = Int(args.next() ?? "") ?? options.outputHeight
        case "--only": options.only.append(args.next() ?? "")
        case "--json": options.json = args.next().map { URL(fileURLWithPath: $0) }
        case "--save": options.save = args.next().map { URL(fileURLWithPath: $0, isDirectory: true) }
        case "--blur": options.blur = true
        case "--test-pattern": options.testPattern = true
        case "--enhance": options.enhance = true
        case "--frame-gen": options.frameGeneration = true
        case "--frame-gen-live": options.frameGenerationLive = Double(args.next() ?? "") ?? 17
        case "--fake-face": options.fakeFace = true
        case "--set": if let pair = args.next() { options.overrides.append(pair) }
        case "--background": options.background = args.next().flatMap { FilterSettings.BackgroundMode(rawValue: $0) }
        case "--camera":
            if let value = args.next() {
                let parts = value.split(separator: "x").compactMap { Double($0) }
                if parts.count == 2 { options.cameras = [CGSize(width: parts[0], height: parts[1])] }
            }
        case "-h", "--help":
            print("usage: mosaico-bench [--image PNG] [--frames N] [--warmup N] [--models DIR] [--output-height H] [--only TEXT] [--camera WxH] [--blur] [--background none|blur|dim|studio|color|image] [--enhance] [--set key=value]... [--fake-face] [--frame-gen] [--frame-gen-live FPS] [--test-pattern] [--json FILE] [--save DIR]")
            exit(0)
        default:
            FileHandle.standardError.write("unknown option \(arg)\n".data(using: .utf8)!)
            exit(2)
        }
    }
    return options
}

/// Renders the test photo (or a synthetic pattern) into a BGRA frame of the camera's size.
func makeCameraFrame(size: CGSize, image url: URL?) -> CVPixelBuffer {
    let pool = PixelBufferPool(width: Int(size.width), height: Int(size.height))!
    let buffer = pool.make()!
    var source: CIImage
    if let url, let image = CIImage(contentsOf: url) {
        source = image
    } else {
        source = CIFilter(name: "CICheckerboardGenerator", parameters: ["inputWidth": 24, kCIInputSharpnessKey: 0.6])!
            .outputImage!.applyingFilter("CITwirlDistortion", parameters: [kCIInputCenterKey: CIVector(x: 400, y: 300), kCIInputRadiusKey: 600])
    }
    let extent = source.extent.isInfinite ? CGRect(origin: .zero, size: size) : source.extent
    let scale = max(size.width / extent.width, size.height / extent.height)
    source = source.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    GPUContext.shared.ciContext.render(source, to: buffer, bounds: CGRect(origin: .zero, size: size), colorSpace: nil)
    return buffer
}

struct Case {
    let name: String
    let configuration: UpscaleConfiguration
}

func cases(options: Options) -> [Case] {
    let output = CGSize(width: options.outputHeight * 16 / 9, height: options.outputHeight)
    var list: [Case] = [
        Case(name: "Lanczos", configuration: UpscaleConfiguration(engine: .lanczos, outputSize: output)),
        Case(name: "MetalFX", configuration: UpscaleConfiguration(engine: .metalFX, outputSize: output)),
    ]
    for factor: Float in [1.5, 2, 4] {
        list.append(Case(name: "Apple LL \(factor)x", configuration: UpscaleConfiguration(engine: .appleLowLatency, outputSize: output, lowLatencyFactor: factor)))
    }
    for height in [540, 720] {
        list.append(Case(name: "Apple SR 4x @\(height)p", configuration: UpscaleConfiguration(engine: .appleSuperResolution, outputSize: output, appleSRInputHeight: height)))
    }
    let models = ModelCatalog.discover(extraDirectories: options.modelsDirectory.map { [$0] } ?? [])
    for model in models {
        for units in ComputeUnitsChoice.allCases {
            list.append(Case(
                name: "\(model.name) \(Int(model.inputSize.width))x\(Int(model.inputSize.height)) [\(units.rawValue)]",
                configuration: UpscaleConfiguration(engine: .coreML, outputSize: output, modelURL: model.url, computeUnits: units)
            ))
        }
    }
    if !options.only.isEmpty {
        list = list.filter { item in options.only.contains { item.name.localizedCaseInsensitiveContains($0) } }
    }
    return list
}

struct BenchResult: Codable {
    var camera: String
    var engine: String
    var summary: String
    var error: String?
    var srMeanMs: Double
    var srP95Ms: Double
    var filterMeanMs: Double
    var segmentMeanMs: Double
    var faceMeanMs: Double
    var postMeanMs: Double
    var totalMeanMs: Double
    var totalP95Ms: Double
    var fps: Double
}

func mean(_ values: [Double]) -> Double { values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count) }
func p95(_ values: [Double]) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
}

let options = parseOptions()
var results: [BenchResult] = []
let device = GPUContext.shared.device
print("mosaico-bench on \(device.name), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
print("frames per case: \(options.frames) (after \(options.warmup) warm-up), output \(options.outputHeight * 16 / 9)x\(options.outputHeight), background: \(options.background?.rawValue ?? (options.blur ? "blur" : "none")), enhancements: \(options.enhance)")
print("")
func pad(_ text: String, _ width: Int) -> String { text.count >= width ? text : text + String(repeating: " ", count: width - text.count) }
print(pad("camera", 10) + pad("engine", 46) + "   SR ms  SR p95  filter    mask   faces    post   total     fps")

if options.frameGeneration {
    // Interpolation cost between two test-pattern frames 1/17 s apart, at each phase used.
    let pattern = TestPatternSource()
    let a = pattern.makeFrame(at: 1.0)!, b = pattern.makeFrame(at: 1.0 + 1 / 17.0)!
    let generator = FrameGenerator()
    print("Frame generation (VTLowLatencyFrameInterpolation, 1280x720, BGRA):")
    for phase: Float in [0.25, 0.5, 0.75] {
        let result = generator.benchmarkInterpolation(a, b, phase: phase, iterations: options.frames)
        if let error = result.error {
            print("  phase \(phase): \(error)")
        } else {
            print(String(format: "  phase %.2f: %.2f ms per generated frame", phase, result.ms))
        }
    }
    print("")
}

if let inputRate = options.frameGenerationLive {
    // Real-time check: a synthetic camera at `inputRate` fps through the frame generator for 6 s.
    let pattern = TestPatternSource()
    let generator = FrameGenerator()
    generator.setEnabled(true)
    let counter = NSLock()
    var outputs = 0
    var lastOutput = 0.0
    var maxGap = 0.0
    generator.onFrame = { _, _ in
        counter.withLock {
            let now = CACurrentMediaTime()
            if lastOutput > 0 { maxGap = max(maxGap, now - lastOutput) }
            lastOutput = now
            outputs += 1
        }
    }
    let start = CACurrentMediaTime()
    var index = 0
    print(String(format: "Frame generation live test: synthetic camera at %.1f fps for 6 s", inputRate))
    while CACurrentMediaTime() - start < 6 {
        index += 1
        // Some jitter, like a real USB camera.
        let due = start + Double(index) / inputRate + Double.random(in: -0.004...0.004)
        while CACurrentMediaTime() < due { usleep(500) }
        let frame = pattern.makeFrame(at: Double(index) / inputRate)!
        generator.submit(frame, time: CMClockGetTime(CMClockGetHostTimeClock()))
        if index % Int(inputRate) == 0, let status = generator.statusText() { print("  " + status) }
    }
    Thread.sleep(forTimeInterval: 0.2)
    counter.withLock {
        let elapsed = CACurrentMediaTime() - start
        print(String(format: "  result: %d input frames → %d output frames in %.1f s = %.1f fps out, largest gap %.0f ms", index, outputs, elapsed, Double(outputs) / elapsed, maxGap * 1000))
    }
    print("")
}

var settings = FilterSettings.default
settings.background = options.background ?? (options.blur ? .blur : .none)
if options.enhance {
    settings.followFace = true
    settings.faceLight = 0.5
    settings.skinSmoothing = 0.5
    settings.autoExposure = true
    settings.autoWhiteBalance = true
    settings.glow = 0.3
}
for pair in options.overrides {
    let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
    guard parts.count == 2 else { continue }
    let number = Double(parts[1]) ?? 0, flag = parts[1] == "1" || parts[1] == "true"
    switch parts[0] {
    case "faceLight": settings.faceLight = number
    case "skinSmoothing": settings.skinSmoothing = number
    case "glow": settings.glow = number
    case "autoExposure": settings.autoExposure = flag
    case "autoWhiteBalance": settings.autoWhiteBalance = flag
    case "followFace": settings.followFace = flag
    case "followFaceFraming": settings.followFaceFraming = number
    default: FileHandle.standardError.write("unknown setting \(parts[0])\n".data(using: .utf8)!)
    }
}


for camera in options.cameras {
    let frame = options.testPattern
        ? TestPatternSource().makeFrame(at: 1.0)!
        : makeCameraFrame(size: camera, image: options.image)
    let cameraName = "\(Int(camera.width))x\(Int(camera.height))"
    for item in cases(options: options) {
        let processor = FrameProcessor(upscale: item.configuration)
        processor.update(settings: settings)
        if options.fakeFace {
            // A typical webcam face: about a quarter of the frame height, slightly above centre.
            let h = camera.height * 0.26
            processor.benchmarkFaces = [CGRect(x: camera.width / 2 - h * 0.4, y: camera.height * 0.5, width: h * 0.8, height: h)]
        }
        var summary = ""
        var engineError: String?
        processor.onStats = { stats in
            summary = stats.engineSummary
            engineError = stats.engineError
        }
        var srTimes: [Double] = [], totals: [Double] = [], filters: [Double] = [], posts: [Double] = [], segments: [Double] = [], faces: [Double] = []
        var time = CMTime(value: 0, timescale: 25)
        let total = options.warmup + options.frames
        for index in 0..<total {
            if index == total - 1, let save = options.save {
                let folder = save.appendingPathComponent("\(cameraName)-\(item.name.replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "/", with: "-"))")
                processor.requestSnapshot(into: folder)
            }
            time = CMTimeAdd(time, CMTime(value: 1, timescale: 25))
            let timings = autoreleasepool { processor.process(frame, time: time) }
            guard let timings, index >= options.warmup else { continue }
            srTimes.append(timings.upscale)
            totals.append(timings.total)
            filters.append(timings.filter)
            posts.append(timings.post + timings.convert)
            segments.append(timings.segment)
            faces.append(timings.faces)
        }
        // Force a final stats callback to learn which engine actually ran.
        Thread.sleep(forTimeInterval: 0.55)
        _ = processor.process(frame, time: CMTimeAdd(time, CMTime(value: 1, timescale: 25)))
        let result = BenchResult(
            camera: cameraName, engine: item.name, summary: summary, error: engineError,
            srMeanMs: mean(srTimes), srP95Ms: p95(srTimes), filterMeanMs: mean(filters), segmentMeanMs: mean(segments), faceMeanMs: mean(faces),
            postMeanMs: mean(posts), totalMeanMs: mean(totals), totalP95Ms: p95(totals),
            fps: mean(totals) > 0 ? 1000 / mean(totals) : 0
        )
        results.append(result)
        let label = engineError != nil ? "\(item.name) (FELL BACK)" : item.name
        print(pad(cameraName, 10) + pad(label, 46) + String(format: "%8.1f%8.1f%8.1f%8.1f%8.1f%8.1f%8.1f%8.1f",
                     result.srMeanMs, result.srP95Ms, result.filterMeanMs,
                     result.segmentMeanMs, result.faceMeanMs, result.postMeanMs, result.totalMeanMs, result.fps))
        if let engineError { print("           ↳ \(engineError)") }
    }
}

if let json = options.json {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(results).write(to: json)
    print("\nwrote \(json.path)")
}
