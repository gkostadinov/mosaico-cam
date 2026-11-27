import Foundation
import Synchronization

/// The microphone's settings (saved with the app's other settings).
struct VoiceSettings: Codable, Equatable, Sendable {
    enum Suppression: String, Codable, CaseIterable, Identifiable, Sendable {
        case off, rnnoise, deepFilterNet
        var id: String { rawValue }
        var title: String {
            switch self {
            case .off: "Off"
            case .rnnoise: "RNNoise (light)"
            case .deepFilterNet: "DeepFilterNet 3"
            }
        }
    }

    enum Hum: Int, Codable, CaseIterable, Identifiable, Sendable {
        case off = 0, hz50 = 50, hz60 = 60
        var id: Int { rawValue }
        var title: String { self == .off ? "Off" : "\(rawValue) Hz" }
    }

    /// Neural noise suppression and how far it may turn noise down (0 = barely, 1 = all the way).
    var suppression: Suppression = .deepFilterNet
    var suppressionStrength: Double = 0.85
    /// An 80 Hz low cut: rumble, desk knocks, wind.
    var lowCut = true
    /// Mains hum and its harmonics.
    var hum: Hum = .off
    /// Turns the room down further between sentences.
    var gate = false
    /// Presence: a gentle lift around 3.5 kHz for speech that cuts through.
    var clarity = 0.3
    /// Auto level: speech brought to `targetLevel` dBFS, boosting at most `maxBoost` dB.
    var autoLevel = true
    var targetLevel = -20.0
    var maxBoost = 24.0
    /// The level with auto level off (dB).
    var manualGain = 0.0

    static let `default` = VoiceSettings()

    init() {}

    // Settings saved by an older version keep working: missing fields take their defaults.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = VoiceSettings()
        suppression = try c.decodeIfPresent(Suppression.self, forKey: .suppression) ?? d.suppression
        suppressionStrength = try c.decodeIfPresent(Double.self, forKey: .suppressionStrength) ?? d.suppressionStrength
        lowCut = try c.decodeIfPresent(Bool.self, forKey: .lowCut) ?? d.lowCut
        hum = try c.decodeIfPresent(Hum.self, forKey: .hum) ?? d.hum
        gate = try c.decodeIfPresent(Bool.self, forKey: .gate) ?? d.gate
        clarity = try c.decodeIfPresent(Double.self, forKey: .clarity) ?? d.clarity
        autoLevel = try c.decodeIfPresent(Bool.self, forKey: .autoLevel) ?? d.autoLevel
        targetLevel = try c.decodeIfPresent(Double.self, forKey: .targetLevel) ?? d.targetLevel
        maxBoost = try c.decodeIfPresent(Double.self, forKey: .maxBoost) ?? d.maxBoost
        manualGain = try c.decodeIfPresent(Double.self, forKey: .manualGain) ?? d.manualGain
    }
}

/// Levels for the meters, in dBFS (−120 when silent).
struct VoiceMeters: Equatable, Sendable {
    var input: Float = -120          // the microphone, before anything
    var output: Float = -120         // what apps receive
    var gain: Float = 0              // auto level's gain now (dB)
    var reduction: Float = 0         // noise removed: input minus output in pauses (dB)
    var speech: Float = 0            // voice activity 0…1
    var processMs: Float = 0         // filter time per 10 ms frame
    var underruns = 0                // times the virtual microphone ran dry
    var note: String?                // e.g. the neural engine that isn't available
}

// MARK: - Building blocks

/// A biquad (RBJ cookbook), in doubles: a 50 Hz notch with a Q of 30 sits very close to the unit circle.
struct Biquad {
    private var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    private var z1 = 0.0, z2 = 0.0

    static func highPass(_ f: Double, q: Double = 0.7071, rate: Double) -> Biquad {
        let w = 2 * .pi * f / rate, alpha = sin(w) / (2 * q), cw = cos(w)
        return Biquad(b: [(1 + cw) / 2, -(1 + cw), (1 + cw) / 2], a: [1 + alpha, -2 * cw, 1 - alpha])
    }

    static func notch(_ f: Double, q: Double, rate: Double) -> Biquad {
        let w = 2 * .pi * f / rate, alpha = sin(w) / (2 * q), cw = cos(w)
        return Biquad(b: [1, -2 * cw, 1], a: [1 + alpha, -2 * cw, 1 - alpha])
    }

    static func peak(_ f: Double, q: Double, gainDB: Double, rate: Double) -> Biquad {
        let A = pow(10, gainDB / 40), w = 2 * .pi * f / rate, alpha = sin(w) / (2 * q), cw = cos(w)
        return Biquad(b: [1 + alpha * A, -2 * cw, 1 - alpha * A], a: [1 + alpha / A, -2 * cw, 1 - alpha / A])
    }

    private init(b: [Double], a: [Double]) {
        b0 = b[0] / a[0]; b1 = b[1] / a[0]; b2 = b[2] / a[0]; a1 = a[1] / a[0]; a2 = a[2] / a[0]
    }

    /// Keeps the filter's memory: coefficients change without a click.
    mutating func retune(_ other: Biquad) {
        b0 = other.b0; b1 = other.b1; b2 = other.b2; a1 = other.a1; a2 = other.a2
    }

    @inline(__always) mutating func process(_ x: Double) -> Double {
        let y = b0 * x + z1           // transposed direct form II
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}

/// A noise suppressor working on 10 ms frames at 48 kHz, in place, samples in −1…1.
protocol NoiseSuppressor: AnyObject {
    var frameLength: Int { get }
    /// Delay it adds, in samples (the dry signal is delayed by this much to blend).
    var latency: Int { get }
    /// 0…1: how far noise may be turned down.
    func setStrength(_ strength: Float)
    /// Returns how likely the frame is speech, 0…1.
    func process(_ frame: UnsafeMutablePointer<Float>) -> Float
}

/// RNNoise (Xiph, BSD-3-Clause; the classic 2017 model): a small recurrent network that sets
/// gains for 22 bands plus a pitch filter. About 1 % of one core.
final class RNNoiseSuppressor: NoiseSuppressor {
    let frameLength = 480
    let latency = 480
    private let state: OpaquePointer
    private var scaled = [Float](repeating: 0, count: 480)
    private var dry: [Float]
    private var strength: Float = 1

    init() {
        state = rnnoise_create(nil)
        dry = [Float](repeating: 0, count: 480)
    }

    deinit { rnnoise_destroy(state) }

    func setStrength(_ strength: Float) { self.strength = max(0, min(1, strength)) }

    func process(_ frame: UnsafeMutablePointer<Float>) -> Float {
        for i in 0..<frameLength { scaled[i] = frame[i] * 32768 }
        let vad = scaled.withUnsafeMutableBufferPointer { s in rnnoise_process_frame(state, s.baseAddress, s.baseAddress) }
        // RNNoise has no limit of its own: blend back some of the (equally delayed) original.
        let wet = strength, keep = 1 - strength
        for i in 0..<frameLength {
            let input = frame[i]
            frame[i] = scaled[i] / 32768 * wet + dry[i] * keep
            dry[i] = input
        }
        return vad
    }
}

/// DeepFilterNet 3 (Schröter et al., MIT/Apache-2.0): a full-band 48 kHz network that
/// predicts ERB gains and a deep filter for the low bands. Built by scripts/build_deepfilternet.sh.
final class DeepFilterNetSuppressor: NoiseSuppressor {
    let frameLength: Int
    let latency: Int
    private let net: DeepFilterNet
    private var out: [Float]

    init?(strength: Float) {
        guard let net = DeepFilterNet(attenuationLimitDB: Self.limit(strength)) else { return nil }
        self.net = net
        frameLength = net.frameLength
        latency = net.latency   // 30 ms: its STFT overlap plus two frames of look-ahead
        out = [Float](repeating: 0, count: net.frameLength)
    }

    /// Strength 0…1 → the most it may attenuate: 6 dB (a touch) to 100 dB (everything it can).
    private static func limit(_ strength: Float) -> Float { strength >= 0.99 ? 100 : 6 + 54 * max(0, strength) }

    func setStrength(_ strength: Float) { net.setAttenuationLimit(Self.limit(strength)) }

    func process(_ frame: UnsafeMutablePointer<Float>) -> Float {
        let snr = out.withUnsafeMutableBufferPointer { o in net.process(UnsafePointer(frame), o.baseAddress!) }
        for i in 0..<frameLength { frame[i] = out[i] }
        // Its local SNR (dB) as a speech likelihood: about −15 for noise, 20+ for clear speech.
        return max(0, min(1, (snr + 5) / 20))
    }
}

// MARK: - The chain

/// Low cut → hum notches → noise suppression → gate → clarity → auto level → limiter,
/// on 10 ms frames of 48 kHz mono. Owned by one processing thread.
final class VoiceChain {
    static let frame = 480
    let rate = VirtualMicConfig.sampleRate

    private(set) var settings = VoiceSettings()
    private(set) var suppressorError: String?
    private var lowCut = Biquad.highPass(80, rate: 48_000)
    private var notches: [Biquad] = []
    private var presence = Biquad.peak(3500, q: 0.8, gainDB: 0, rate: 48_000)
    private var suppressor: NoiseSuppressor?
    // DeepFilterNet's model takes ~70 ms to load: on another queue, swapped in when ready
    // (until then the previous engine, or RNNoise, keeps working).
    private let loader = DispatchQueue(label: "mosaicocam.voice.loader", qos: .userInitiated)
    private let incomingLock = NSLock()
    private var incoming: (generation: Int, suppressor: NoiseSuppressor?)?
    private let hasIncoming = Atomic<Bool>(false)
    private var generation = 0

    // Level tracking (dB).
    private var noiseFloor: Float = -70
    private var speechLevel: Float = -30
    private var gainDB: Float = 0
    private var gateGain: Float = 1
    private var gateHold = 0
    private var limiterGain: Float = 1
    private var lastFrameGain: Float = 1
    private var inPause: Float = -120, outPause: Float = -120

    var latency: Int { suppressor?.latency ?? 0 }

    func apply(_ new: VoiceSettings) {
        let old = settings
        settings = new
        if new.hum != old.hum || notches.isEmpty != (new.hum == .off) {
            notches = new.hum == .off ? [] : (1...4).map { Biquad.notch(Double(new.hum.rawValue * $0), q: 30, rate: rate) }
        }
        presence.retune(.peak(3500, q: 0.8, gainDB: 4 * new.clarity, rate: rate))
        if new.suppression != old.suppression || (suppressor == nil && new.suppression != .off) {
            makeSuppressor()
        }
        suppressor?.setStrength(Float(new.suppressionStrength))
    }

    private func makeSuppressor() {
        suppressorError = nil
        generation += 1
        switch settings.suppression {
        case .off:
            suppressor = nil
        case .rnnoise:
            suppressor = RNNoiseSuppressor()
        case .deepFilterNet:
            guard DeepFilterNet.isAvailable else {
                suppressorError = "DeepFilterNet isn't in this build, so RNNoise is used (see scripts/build_deepfilternet.sh)."
                suppressor = RNNoiseSuppressor()
                break
            }
            if !(suppressor is RNNoiseSuppressor) { suppressor = RNNoiseSuppressor() }   // until it is loaded
            let wanted = generation, strength = Float(settings.suppressionStrength)
            loader.async { [weak self] in
                let net = DeepFilterNetSuppressor(strength: strength)
                guard let self else { return }
                self.incomingLock.lock()
                self.incoming = (wanted, net)
                self.incomingLock.unlock()
                self.hasIncoming.store(true, ordering: .releasing)
            }
        }
        suppressor?.setStrength(Float(settings.suppressionStrength))
    }

    /// Takes a model the loader finished, if it is still the one wanted.
    private func adoptLoaded() {
        incomingLock.lock()
        let ready = incoming
        incoming = nil
        hasIncoming.store(false, ordering: .relaxed)
        incomingLock.unlock()
        guard let ready, ready.generation == generation else { return }
        if let net = ready.suppressor {
            net.setStrength(Float(settings.suppressionStrength))
            suppressor = net
        } else {
            suppressorError = "DeepFilterNet's model didn't load, so RNNoise is used."
        }
    }

    /// Filters one frame in place; returns the levels for the meters.
    func process(_ x: UnsafeMutablePointer<Float>, meters: inout VoiceMeters) {
        if hasIncoming.load(ordering: .acquiring) { adoptLoaded() }
        let n = Self.frame
        let inputLevel = Self.rmsDB(x, n)

        // Low cut and hum: in doubles, per sample.
        if settings.lowCut || !notches.isEmpty {
            for i in 0..<n {
                var v = Double(x[i])
                if settings.lowCut { v = lowCut.process(v) }
                for k in notches.indices { v = notches[k].process(v) }
                x[i] = Float(v)
            }
        }

        // Neural noise suppression; its voice activity drives the gate and auto level.
        var speech: Float
        if let suppressor {
            speech = suppressor.process(x)
        } else {
            speech = inputLevel > noiseFloor + 9 ? 1 : 0
        }
        let level = Self.rmsDB(x, n)
        // A noise floor that falls fast and rises slowly (about 3 dB/s).
        noiseFloor = level < noiseFloor ? level : min(level, noiseFloor + 0.03)
        if suppressor == nil, level < noiseFloor + 6 { speech = 0 }

        // Gate: up to −18 dB between sentences, opening at once, closing after 200 ms.
        if settings.gate {
            if speech > 0.5 { gateHold = 20 } else if gateHold > 0 { gateHold -= 1 }
            let target: Float = gateHold > 0 ? 1 : 0.126
            gateGain += (target - gateGain) * (target > gateGain ? 0.6 : 0.08)
        } else {
            gateGain = 1
        }

        if settings.clarity > 0.01 {
            for i in 0..<n { x[i] = Float(presence.process(Double(x[i]))) }
        }

        // Auto level: follow the voice's level only while speaking; hold it in pauses.
        if settings.autoLevel {
            if speech > 0.6, level > -70 {
                speechLevel += (level - speechLevel) * (level > speechLevel ? 0.15 : 0.03)
                let want = max(-12, min(Float(settings.maxBoost), Float(settings.targetLevel) - speechLevel))
                // Down quickly (30 dB/s); up at 6 dB/s, or 20 dB/s while more than 6 dB short
                // (a quiet voice is up to level within a sentence or two, not after ten seconds).
                let up: Float = want - gainDB > 6 ? 0.2 : 0.06
                gainDB += max(-0.3, min(up, want - gainDB))
            }
        } else {
            gainDB += (Float(settings.manualGain) - gainDB) * 0.2
        }

        // Apply gate × gain, ramped across the frame, then a −1 dBFS peak limiter.
        let frameGain = gateGain * powf(10, gainDB / 20)
        let ceiling: Float = 0.891
        for i in 0..<n {
            let g = lastFrameGain + (frameGain - lastFrameGain) * Float(i + 1) / Float(n)
            var v = x[i] * g
            let peak = abs(v) * limiterGain
            if peak > ceiling { limiterGain = ceiling / abs(v) }              // instant attack
            v *= limiterGain
            limiterGain = min(1, limiterGain + (1 - limiterGain) * 0.0004)   // ~50 ms release
            x[i] = v
        }
        lastFrameGain = frameGain

        let outputLevel = Self.rmsDB(x, n)
        if speech < 0.2 {   // noise removed: compare the pauses before and after
            inPause += (inputLevel - inPause) * 0.05
            outPause += (outputLevel - outPause) * 0.05
        }
        meters.input = inputLevel
        meters.output = outputLevel
        meters.gain = gainDB
        meters.speech = speech
        meters.reduction = max(0, inPause - outPause)
    }

    static func rmsDB(_ x: UnsafePointer<Float>, _ n: Int) -> Float {
        var sum: Float = 0
        for i in 0..<n { sum += x[i] * x[i] }
        let rms = (sum / Float(n)).squareRoot()
        return rms > 1e-6 ? 20 * log10f(rms) : -120
    }

    static func rmsDB(_ x: UnsafeMutablePointer<Float>, _ n: Int) -> Float { rmsDB(UnsafePointer(x), n) }
}
