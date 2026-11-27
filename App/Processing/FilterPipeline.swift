import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// Builds the Core Image graph for one frame. Nothing renders here: the graph is
/// rendered once, on the GPU, into the upscaler's input buffer.
final class FilterPipeline {
    private let cinematicLUT: Data
    private let lutSize = 32

    init() {
        cinematicLUT = FilterPipeline.makeCinematicLUT(size: lutSize)
    }

    /// Per-frame inputs that come from analysis rather than from settings.
    struct FrameContext {
        /// Person mask (white = person) in the oriented camera frame.
        var personMask: CIImage?
        /// Face rectangles in the oriented camera frame.
        var faces: [CGRect] = []
        /// Crop chosen by "Follow face"; nil = centred crop with the manual zoom.
        var framing: CGRect?
        /// Automatic exposure (EV) and white-balance gains.
        var autoExposureEV: Double = 0
        var whiteBalanceGains = SIMD3<Double>(1, 1, 1)
    }

    /// The transform that rotates and mirrors a frame with `extent`, with the result at the origin.
    func orientationTransform(for extent: CGRect, settings: FilterSettings) -> CGAffineTransform {
        var current = CIImage(color: .black).cropped(to: extent)
        var transform = CGAffineTransform.identity
        func apply(_ orientation: CGImagePropertyOrientation) {
            let step = current.orientationTransform(for: orientation)
            transform = transform.concatenating(step)
            current = current.transformed(by: step)
        }
        switch settings.rotation {
        case .none: break
        case .right: apply(.right)
        case .upsideDown: apply(.down)
        case .left: apply(.left)
        }
        if settings.mirrorOutput { apply(.upMirrored) }
        return transform.concatenating(CGAffineTransform(translationX: -current.extent.minX, y: -current.extent.minY))
    }

    /// Rotation and mirroring, applied to the camera frame and to the person mask alike.
    func orient(_ image: CIImage, settings: FilterSettings) -> CIImage {
        image.transformed(by: orientationTransform(for: image.extent, settings: settings))
    }

    /// The largest crop of `extent` with the target aspect (fill), or all of it (fit).
    func baseCrop(extent: CGRect, targetAspect: CGFloat, framing: FilterSettings.Framing) -> CGRect {
        guard framing == .fill else { return extent }
        if extent.width / extent.height > targetAspect {
            let w = extent.height * targetAspect
            return CGRect(x: extent.midX - w / 2, y: extent.minY, width: w, height: extent.height).integral.intersection(extent)
        }
        let h = extent.width / targetAspect
        return CGRect(x: extent.minX, y: extent.midY - h / 2, width: extent.width, height: h).integral.intersection(extent)
    }

    /// Filters `camera` and fits it into `targetSize`.
    func apply(camera: CIImage, context frame: FrameContext, settings s: FilterSettings, targetSize: CGSize) -> CIImage {
        var image = orient(camera, settings: s)
        let extent = image.extent

        // Framing and zoom happen first, so the later filters only touch visible pixels.
        var crop = baseCrop(extent: extent, targetAspect: targetSize.width / targetSize.height, framing: s.framing)
        if let framing = frame.framing {
            crop = framing
        } else if s.zoom > 1.001 {
            let w = crop.width / s.zoom, h = crop.height / s.zoom
            crop = CGRect(x: crop.midX - w / 2, y: crop.midY - h / 2, width: w, height: h)
        }
        crop = crop.integral.intersection(extent)
        image = image.cropped(to: crop)
        let unit = crop.height / 720                 // scales pixel radii with the crop size

        if s.denoise > 0.001 {
            let filter = CIFilter.noiseReduction()
            filter.inputImage = image
            filter.noiseLevel = Float(0.005 + 0.06 * s.denoise)
            filter.sharpness = 0.4   // it used to drop with the strength: the waxy look
            image = filter.outputImage?.cropped(to: crop) ?? image
        }

        // Automatic exposure and white balance come before the user's own adjustments.
        if abs(frame.autoExposureEV) > 0.01 {
            image = Self.brighten(image, ev: frame.autoExposureEV)
        }
        let gains = frame.whiteBalanceGains
        if abs(gains.x - 1) > 0.005 || abs(gains.y - 1) > 0.005 || abs(gains.z - 1) > 0.005 {
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: gains.x, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: gains.y, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: gains.z, w: 0),
            ])
        }

        // Face light and soft skin, inside a feathered mask around each face.
        let faces = frame.faces.filter { $0.intersects(crop) }
        if !faces.isEmpty, s.faceLight > 0.001 || s.skinSmoothing > 0.001, let faceMask = faceMask(for: faces, crop: crop) {
            if s.skinSmoothing > 0.001 {
                // Edge-aware smoothing: blend in a blurred copy only where local contrast is
                // low (skin), not on edges (eyes, brows, hair), and only inside the face mask.
                let blurred = image.clampedToExtent().applyingGaussianBlur(sigma: (1.5 + 3 * s.skinSmoothing) * unit).cropped(to: crop)
                let gain = 9.0
                let flatness = image.applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: blurred])
                    .applyingFilter("CIColorMatrix", parameters: [
                        "inputRVector": CIVector(x: 0.3 * gain, y: 0.59 * gain, z: 0.11 * gain, w: 0),
                        "inputGVector": CIVector(x: 0.3 * gain, y: 0.59 * gain, z: 0.11 * gain, w: 0),
                        "inputBVector": CIVector(x: 0.3 * gain, y: 0.59 * gain, z: 0.11 * gain, w: 0),
                        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                        "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                    ])
                    .applyingFilter("CIColorClamp")
                    .applyingFilter("CIColorInvert")
                let strength = 0.4 + 0.6 * s.skinSmoothing
                let weight = faceMask
                    .applyingFilter("CIColorMatrix", parameters: [
                        "inputRVector": CIVector(x: strength, y: 0, z: 0, w: 0),
                        "inputGVector": CIVector(x: 0, y: strength, z: 0, w: 0),
                        "inputBVector": CIVector(x: 0, y: 0, z: strength, w: 0),
                    ])
                    .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: flatness])
                    .cropped(to: crop)
                image = blurred.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: weight,
                ]).cropped(to: crop)
            }
            if s.faceLight > 0.001 {
                let lit = Self.brighten(image, ev: 0.9 * s.faceLight)
                    .applyingFilter("CIHighlightShadowAdjust", parameters: ["inputShadowAmount": 0.5 * s.faceLight, "inputHighlightAmount": 1.0])
                image = lit.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: faceMask,
                ]).cropped(to: crop)
            }
        }

        if s.background != .none, let personMask = frame.personMask?.cropped(to: crop) {
            let softMask = personMask.clampedToExtent().applyingGaussianBlur(sigma: 2 * unit).cropped(to: crop)
            let backdrop = background(for: s, image: image, crop: crop, unit: unit)
            image = image.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: backdrop, kCIInputMaskImageKey: softMask,
            ]).cropped(to: crop)
        }

        image = applyAdjustments(image, settings: s)
        image = applyLook(image, settings: s)

        if s.glow > 0.001 {
            image = image.clampedToExtent().applyingFilter("CIBloom", parameters: [
                kCIInputRadiusKey: 10 * unit, kCIInputIntensityKey: 0.35 * s.glow,
            ]).cropped(to: crop)
        }

        if s.vignette > 0.001 {
            let filter = CIFilter.vignetteEffect()
            filter.inputImage = image
            filter.center = CGPoint(x: crop.midX, y: crop.midY)
            filter.radius = Float(hypot(crop.width, crop.height) / 2 * 0.9)
            filter.intensity = Float(s.vignette * 0.9)
            filter.falloff = 0.6
            image = filter.outputImage?.cropped(to: crop) ?? image
        }

        // Scale into the target, centred (letterboxed when framing is .fit).
        let scale = min(targetSize.width / crop.width, targetSize.height / crop.height)
        image = image.transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        let lanczos = CIFilter.lanczosScaleTransform()
        lanczos.inputImage = image
        lanczos.scale = Float(scale)
        lanczos.aspectRatio = 1
        image = lanczos.outputImage ?? image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let offset = CGPoint(x: (targetSize.width - crop.width * scale) / 2, y: (targetSize.height - crop.height * scale) / 2)
        image = image.transformed(by: CGAffineTransform(translationX: offset.x, y: offset.y))
        let canvas = CGRect(origin: .zero, size: targetSize)
        if s.framing == .fit || abs(crop.width * scale - targetSize.width) > 1 || abs(crop.height * scale - targetSize.height) > 1 {
            image = image.composited(over: CIImage(color: .black).cropped(to: canvas))
        }
        return image.cropped(to: canvas)
    }

    /// Exposure change that never clips: brightening lifts the midtones with a gamma curve
    /// (whites stay white), darkening scales linearly.
    static func brighten(_ image: CIImage, ev: Double) -> CIImage {
        if ev > 0 {
            return image.applyingFilter("CIGammaAdjust", parameters: ["inputPower": pow(2, -0.6 * ev)])
        }
        return image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: ev])
    }

    /// Soft elliptical masks around the faces (white = face), merged.
    private func faceMask(for faces: [CGRect], crop: CGRect) -> CIImage? {
        var mask: CIImage?
        for face in faces.prefix(4) {
            let center = CGPoint(x: face.midX, y: face.midY + face.height * 0.05)
            let size = max(face.width, face.height)
            let gradient = CIFilter.radialGradient()
            gradient.center = .zero
            gradient.radius0 = Float(size * 0.5)
            gradient.radius1 = Float(size * 1.05)
            gradient.color0 = .white
            gradient.color1 = .black
            guard let disc = gradient.outputImage else { continue }
            let ellipse = disc.transformed(by: CGAffineTransform(scaleX: 1, y: 1.3).concatenating(CGAffineTransform(translationX: center.x, y: center.y)))
            mask = mask.map { ellipse.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: $0]) } ?? ellipse
        }
        return mask?.cropped(to: crop)
    }

    private var cachedBackground: (path: String, image: CIImage)?

    /// What goes behind the person for each background mode.
    private func background(for s: FilterSettings, image: CIImage, crop: CGRect, unit: CGFloat) -> CIImage {
        switch s.background {
        case .none:
            return image
        case .blur:
            return image.clampedToExtent().applyingGaussianBlur(sigma: (4 + 36 * s.backgroundBlurStrength) * unit).cropped(to: crop)
        case .dim:
            return image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -0.8 - 2 * s.backgroundBlurStrength])
                .clampedToExtent().applyingGaussianBlur(sigma: 3 * unit).cropped(to: crop)
        case .studio:
            let gradient = CIFilter.radialGradient()
            gradient.center = CGPoint(x: crop.midX, y: crop.midY + crop.height * 0.1)
            gradient.radius0 = Float(crop.height * 0.15)
            gradient.radius1 = Float(crop.width * 0.75)
            gradient.color0 = CIColor(red: 0.42, green: 0.43, blue: 0.46)
            gradient.color1 = CIColor(red: 0.10, green: 0.10, blue: 0.12)
            return gradient.outputImage?.cropped(to: crop) ?? image
        case .color:
            let c = s.backgroundColor
            return CIImage(color: CIColor(red: c.red, green: c.green, blue: c.blue)).cropped(to: crop)
        case .image:
            guard let path = s.backgroundImagePath else { return image.clampedToExtent().applyingGaussianBlur(sigma: 20 * unit).cropped(to: crop) }
            if cachedBackground?.path != path, let loaded = CIImage(contentsOf: URL(fileURLWithPath: path), options: [.applyOrientationProperty: true]) {
                cachedBackground = (path, loaded)
            }
            guard let picture = cachedBackground?.image else { return image }
            let scale = max(crop.width / picture.extent.width, crop.height / picture.extent.height)
            let scaled = picture.transformed(by: CGAffineTransform(translationX: -picture.extent.minX, y: -picture.extent.minY))
                .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            return scaled.transformed(by: CGAffineTransform(
                translationX: crop.midX - scaled.extent.width / 2, y: crop.midY - scaled.extent.height / 2
            )).cropped(to: crop)
        }
    }

    /// Post-upscale detail: luminance sharpening at the output resolution.
    func sharpen(_ image: CIImage, amount: Double) -> CIImage {
        guard amount > 0.001 else { return image }
        let filter = CIFilter.sharpenLuminance()
        filter.inputImage = image
        filter.sharpness = Float(amount)
        filter.radius = Float(1.2 * image.extent.height / 1080 + 0.5)
        return filter.outputImage?.cropped(to: image.extent) ?? image
    }

    private func applyAdjustments(_ input: CIImage, settings s: FilterSettings) -> CIImage {
        var image = input
        let extent = input.extent
        if abs(s.exposure) > 0.001 {
            let filter = CIFilter.exposureAdjust()
            filter.inputImage = image
            filter.ev = Float(s.exposure)
            image = filter.outputImage ?? image
        }
        if abs(s.brightness) > 0.001 || abs(s.contrast - 1) > 0.001 || abs(s.saturation - 1) > 0.001 {
            let filter = CIFilter.colorControls()
            filter.inputImage = image
            filter.brightness = Float(s.brightness)
            filter.contrast = Float(s.contrast)
            filter.saturation = Float(s.saturation)
            image = filter.outputImage ?? image
        }
        if abs(s.vibrance) > 0.001 {
            let filter = CIFilter.vibrance()
            filter.inputImage = image
            filter.amount = Float(s.vibrance)
            image = filter.outputImage ?? image
        }
        if abs(s.warmth) > 0.001 || abs(s.tint) > 0.001 {
            // Telling Core Image the light was bluer than neutral warms the picture, and vice versa.
            let filter = CIFilter.temperatureAndTint()
            filter.inputImage = image
            filter.neutral = CIVector(x: 6500 + 2500 * s.warmth, y: 40 * s.tint)
            filter.targetNeutral = CIVector(x: 6500, y: 0)
            image = filter.outputImage ?? image
        }
        return image.cropped(to: extent)
    }

    private func applyLook(_ input: CIImage, settings s: FilterSettings) -> CIImage {
        guard s.look != .none, s.lookIntensity > 0.001 else { return input }
        let extent = input.extent
        let styled: CIImage
        switch s.look {
        case .none:
            return input
        case .vivid:
            styled = input.applyingFilter("CIVibrance", parameters: ["inputAmount": 0.6])
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.15, kCIInputContrastKey: 1.08])
        case .warm:
            styled = input.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 7800, y: 10), "inputTargetNeutral": CIVector(x: 6500, y: 0),
            ])
        case .cool:
            styled = input.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 5200, y: -5), "inputTargetNeutral": CIVector(x: 6500, y: 0),
            ])
        case .cinematic:
            styled = input.applyingFilter("CIColorCubeWithColorSpace", parameters: [
                "inputCubeDimension": lutSize, "inputCubeData": cinematicLUT, "inputColorSpace": NSNull(),
            ])
        case .fade:
            styled = input.applyingFilter("CIPhotoEffectFade")
        case .mono:
            styled = input.applyingFilter("CIPhotoEffectMono")
        case .noir:
            styled = input.applyingFilter("CIPhotoEffectNoir")
        case .chrome:
            styled = input.applyingFilter("CIPhotoEffectChrome")
        case .instant:
            styled = input.applyingFilter("CIPhotoEffectInstant")
        case .sepia:
            styled = input.applyingFilter("CISepiaTone", parameters: [kCIInputIntensityKey: 0.85])
        case .dramatic:
            styled = input.applyingFilter("CIHighlightShadowAdjust", parameters: ["inputShadowAmount": 0.6, "inputHighlightAmount": 0.7])
                .applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.25, kCIInputSaturationKey: 0.85])
        }
        if s.lookIntensity >= 0.999 { return styled.cropped(to: extent) }
        return input.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: styled, kCIInputTimeKey: s.lookIntensity,
        ]).cropped(to: extent)
    }

    /// Teal shadows, warm highlights, gentle S-curve.
    private static func makeCinematicLUT(size: Int) -> Data {
        var cube = [Float](repeating: 0, count: size * size * size * 4)
        var offset = 0
        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    var rgb = [Float(r), Float(g), Float(b)].map { $0 / Float(size - 1) }
                    let luma = 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2]
                    let shadow = max(0, 1 - luma * 2), highlight = max(0, luma * 2 - 1)
                    let teal: [Float] = [-0.06, 0.02, 0.07], orange: [Float] = [0.08, 0.02, -0.06]
                    for c in 0..<3 {
                        var v = rgb[c] + teal[c] * shadow + orange[c] * highlight
                        v = v + 0.12 * (v - 0.5) * (1 - abs(2 * v - 1))  // S-curve
                        rgb[c] = min(max(v, 0), 1)
                    }
                    cube[offset] = rgb[0]
                    cube[offset + 1] = rgb[1]
                    cube[offset + 2] = rgb[2]
                    cube[offset + 3] = 1
                    offset += 4
                }
            }
        }
        return cube.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}
