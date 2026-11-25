import Foundation

/// Every user-adjustable image setting. Persisted as JSON in UserDefaults; decoding
/// tolerates missing keys, so settings saved by older builds keep working.
struct FilterSettings: Codable, Equatable, Sendable {
    var look: LookPreset = .none
    var lookIntensity: Double = 1

    var exposure: Double = 0        // EV, -2 … 2
    var brightness: Double = 0      // -0.3 … 0.3
    var contrast: Double = 1        // 0.5 … 1.5
    var saturation: Double = 1      // 0 … 2
    var vibrance: Double = 0        // -1 … 1
    var warmth: Double = 0          // -1 (cool) … 1 (warm)
    var tint: Double = 0            // -1 (green) … 1 (magenta)
    var vignette: Double = 0        // 0 … 1
    var glow: Double = 0            // 0 … 1, soft light / bloom

    var denoise: Double = 0         // 0 … 1, before upscaling
    var sharpen: Double = 0         // 0 … 1, after upscaling

    // Face and light enhancements (need Vision face detection).
    var followFace = false
    var followFaceFraming: Double = 0.5   // 0 = wide (upper body) … 1 = tight (head)
    var followFaceSpeed: Double = 0.5     // 0 = slow, smooth … 1 = fast
    var faceLight: Double = 0             // 0 … 1, brighten the face locally
    var skinSmoothing: Double = 0         // 0 … 1, edge-preserving smoothing on the face
    var autoExposure = false              // keep the face (or scene) at a steady brightness
    var autoWhiteBalance = false          // grey-world white balance, smoothed over time

    var background: BackgroundMode = .none
    var backgroundBlurStrength: Double = 0.5   // 0 … 1 (blur and dim)
    var backgroundColor = RGBColor(red: 0.16, green: 0.18, blue: 0.22)
    var backgroundImagePath: String?

    var mirrorOutput = false
    var mirrorPreview = true
    var rotation: Rotation = .none
    var zoom: Double = 1            // 1 … 3, centred digital zoom (when not following a face)
    var framing: Framing = .fill

    static let `default` = FilterSettings()

    /// True when any enabled setting needs face detection.
    var needsFaces: Bool { followFace || faceLight > 0.001 || skinSmoothing > 0.001 || autoExposure }

    enum Rotation: Int, Codable, CaseIterable, Identifiable, Sendable {
        case none = 0, right = 90, upsideDown = 180, left = 270
        var id: Int { rawValue }
        var title: String { "\(rawValue)°" }
    }

    enum Framing: String, Codable, CaseIterable, Identifiable, Sendable {
        /// Crop to 16:9 and fill the frame.
        case fill
        /// Show the whole camera picture with black bars.
        case fit
        var id: String { rawValue }
        var title: String { self == .fill ? "Fill 16:9" : "Fit (bars)" }
    }

    enum BackgroundMode: String, Codable, CaseIterable, Identifiable, Sendable {
        case none, blur, dim, studio, color, image
        var id: String { rawValue }
        var title: String {
            switch self {
            case .none: "Off"
            case .blur: "Blur"
            case .dim: "Dim"
            case .studio: "Studio"
            case .color: "Colour"
            case .image: "Image"
            }
        }
    }

    struct RGBColor: Codable, Equatable, Sendable {
        var red: Double
        var green: Double
        var blue: Double
    }

    private enum LegacyKeys: String, CodingKey { case backgroundBlur }

    init() {}

    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            ((try? c.decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
        }
        look = value(.look, look)
        lookIntensity = value(.lookIntensity, lookIntensity)
        exposure = value(.exposure, exposure)
        brightness = value(.brightness, brightness)
        contrast = value(.contrast, contrast)
        saturation = value(.saturation, saturation)
        vibrance = value(.vibrance, vibrance)
        warmth = value(.warmth, warmth)
        tint = value(.tint, tint)
        vignette = value(.vignette, vignette)
        glow = value(.glow, glow)
        denoise = value(.denoise, denoise)
        sharpen = value(.sharpen, sharpen)
        followFace = value(.followFace, followFace)
        followFaceFraming = value(.followFaceFraming, followFaceFraming)
        followFaceSpeed = value(.followFaceSpeed, followFaceSpeed)
        faceLight = value(.faceLight, faceLight)
        skinSmoothing = value(.skinSmoothing, skinSmoothing)
        autoExposure = value(.autoExposure, autoExposure)
        autoWhiteBalance = value(.autoWhiteBalance, autoWhiteBalance)
        background = value(.background, background)
        backgroundBlurStrength = value(.backgroundBlurStrength, backgroundBlurStrength)
        backgroundColor = value(.backgroundColor, backgroundColor)
        backgroundImagePath = value(.backgroundImagePath, backgroundImagePath)
        mirrorOutput = value(.mirrorOutput, mirrorOutput)
        mirrorPreview = value(.mirrorPreview, mirrorPreview)
        rotation = value(.rotation, rotation)
        zoom = value(.zoom, zoom)
        framing = value(.framing, framing)
        if !c.contains(.background), let legacy = try? decoder.container(keyedBy: LegacyKeys.self),
           (try? legacy.decodeIfPresent(Bool.self, forKey: .backgroundBlur)) == true {
            background = .blur
        }
    }
}

enum LookPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case none, vivid, warm, cool, cinematic, fade, mono, noir, chrome, instant, sepia, dramatic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: "Natural"
        case .vivid: "Vivid"
        case .warm: "Warm"
        case .cool: "Cool"
        case .cinematic: "Cinematic"
        case .fade: "Fade"
        case .mono: "Mono"
        case .noir: "Noir"
        case .chrome: "Chrome"
        case .instant: "Instant"
        case .sepia: "Sepia"
        case .dramatic: "Dramatic"
        }
    }
}

/// Settings for the super-resolution stage, persisted alongside the filters.
struct UpscaleSettings: Codable, Equatable, Sendable {
    var engine: UpscaleEngineKind = .coreML
    var outputHeight: Int = 2160
    var lowLatencyFactor: Float = 1.5
    var appleSRInputHeight: Int = 540
    var modelPath: String?
    var computeUnits: ComputeUnitsChoice = .gpu
    /// Pick the selected model family's input size that matches the camera (no needless resampling).
    var matchModelToCamera = true
    /// Interpolate camera frames up to 25 fps when the camera delivers fewer (VideoToolbox ML).
    var frameGeneration = false

    static let outputHeights = [2160, 1440, 1080, 720]

    init() {}

    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            ((try? c.decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
        }
        engine = value(.engine, engine)
        outputHeight = value(.outputHeight, outputHeight)
        lowLatencyFactor = value(.lowLatencyFactor, lowLatencyFactor)
        appleSRInputHeight = value(.appleSRInputHeight, appleSRInputHeight)
        modelPath = value(.modelPath, modelPath)
        computeUnits = value(.computeUnits, computeUnits)
        matchModelToCamera = value(.matchModelToCamera, matchModelToCamera)
        frameGeneration = value(.frameGeneration, frameGeneration)
    }

    var outputSize: CGSize {
        CGSize(width: outputHeight * 16 / 9, height: outputHeight)
    }

    func configuration() -> UpscaleConfiguration {
        UpscaleConfiguration(
            engine: engine,
            outputSize: outputSize,
            lowLatencyFactor: lowLatencyFactor,
            appleSRInputHeight: appleSRInputHeight,
            modelURL: modelPath.map { URL(fileURLWithPath: $0) },
            computeUnits: computeUnits
        )
    }
}
