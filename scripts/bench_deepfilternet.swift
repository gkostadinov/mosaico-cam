// DeepFilterNet3 benchmark through App/Audio/DeepFilterNet.swift; built and run by
// scripts/bench_deepfilternet.sh. Mixes noise into a clean 48 kHz mono speech file at a set SNR,
// enhances it frame by frame and reports the speed (real-time factor, ms per frame) and the noise
// reduction. Writes clean.wav, noisy.wav and enhanced-*.wav next to the input.
//
//   dfn-bench speech.wav [--snr 5]
import Accelerate
import AVFoundation
import Foundation

@main
struct DeepFilterNetBench {
    static func main() throws {
        var args = Array(CommandLine.arguments.dropFirst())
        var snr: Float = 5
        if let i = args.firstIndex(of: "--snr"), i + 1 < args.count { snr = Float(args[i + 1]) ?? snr; args.removeSubrange(i...i + 1) }
        guard let input = args.first else { fail("usage: dfn-bench speech.wav [--snr dB]") }
        let dir = URL(fileURLWithPath: input).deletingLastPathComponent()
        let rate = DeepFilterNet.sampleRate
        guard DeepFilterNet.isAvailable else { fail(DeepFilterNet.unavailableReason ?? "unavailable") }

        // Clean speech: 2 s of silence before it (noise only), 1 s after.
        let speech = try readMono(URL(fileURLWithPath: input), rate: rate)
        let clean = [Float](repeating: 0, count: 2 * rate) + speech + [Float](repeating: 0, count: rate)
        let n = clean.count / 480 * 480
        let cleanN = Array(clean[0..<n])

        // Which 10 ms frames hold speech, and which are silent (from the clean signal).
        let frameDB = stride(from: 0, to: n, by: 480).map { rmsDB(cleanN, $0..<($0 + 480)) }
        let peakDB = frameDB.max() ?? 0
        let speechFrames = frameDB.indices.filter { frameDB[$0] > peakDB - 30 }
        // Silent frames at least 0.3 s from speech (no reverb/tails), skipping the first 0.5 s.
        let silentFrames = frameDB.indices.filter { f in
            f >= 50 && (max(0, f - 30)...min(frameDB.count - 1, f + 30)).allSatisfy { frameDB[$0] < peakDB - 60 }
        }

        // Noise: white + pink + a fan (blade tone with harmonics, motor hum, rumble), at `snr` dB
        // below the speech power during speech.
        let noise = makeNoise(count: n, rate: Float(rate))
        let speechPower = meanPower(cleanN, frames: speechFrames)
        let noisePower = meanPower(noise, frames: Array(frameDB.indices))
        let scale = sqrt(speechPower / noisePower / pow(10, snr / 10))
        var noisy = zip(cleanN, noise).map { $0 + $1 * scale }
        let peak = noisy.map(abs).max() ?? 1
        var cleanRef = cleanN
        if peak > 0.9 { // keep it unclipped: scale both
            let g = 0.9 / peak
            noisy = noisy.map { $0 * g }
            cleanRef = cleanRef.map { $0 * g }
        }
        try writeMono(cleanRef, to: dir.appendingPathComponent("clean.wav"), rate: rate)
        try writeMono(noisy, to: dir.appendingPathComponent("noisy.wav"), rate: rate)

        let seconds = Double(n) / Double(rate)
        print(String(format: "Input: %.1f s at %d Hz, %d frames; noise mixed in at %.1f dB SNR (white + pink + fan hum)",
                     seconds, rate, n / 480, snr))
        print("Speech frames: \(speechFrames.count), noise-only frames: \(silentFrames.count)")
        print(String(format: "Noisy:    noise-only %6.1f dBFS, speech %6.1f dBFS, est. SNR %5.1f dB, SI-SDR %5.1f dB",
                     rmsDB(noisy, frames: silentFrames), rmsDB(noisy, frames: speechFrames),
                     estimatedSNR(noisy, speechFrames, silentFrames), siSDR(noisy, cleanRef, from: 50 * 480)))
        print("")

        let configs: [(name: String, limit: Float, beta: Float)] = [
            ("default", 100, 0), ("postfilter", 100, 0.02), ("limit-12dB", 12, 0),
        ]
        for config in configs {
            let start = DispatchTime.now().uptimeNanoseconds
            guard let net = DeepFilterNet(attenuationLimitDB: config.limit) else { fail("couldn't create DeepFilterNet") }
            let initMS = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            if config.beta > 0 { net.setPostFilterBeta(config.beta) }
            let hop = net.frameLength
            precondition(hop == 480, "unexpected frame length \(hop)")

            var enhanced = [Float](repeating: 0, count: n)
            var times = [Double]()
            times.reserveCapacity(n / hop)
            noisy.withUnsafeBufferPointer { src in
                enhanced.withUnsafeMutableBufferPointer { dst in
                    for offset in stride(from: 0, to: n, by: hop) {
                        let t0 = DispatchTime.now().uptimeNanoseconds
                        net.process(src.baseAddress! + offset, dst.baseAddress! + offset)
                        times.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
                    }
                }
            }
            try writeMono(enhanced, to: dir.appendingPathComponent("enhanced-\(config.name).wav"), rate: rate)

            let total = times.reduce(0, +)
            let sorted = times.sorted()
            let delay = bestDelay(enhanced, cleanRef, maxLag: 4800)
            let aligned = Array(enhanced[delay...]) + [Float](repeating: 0, count: delay)
            let noiseIn = rmsDB(noisy, frames: silentFrames), noiseOut = rmsDB(aligned, frames: silentFrames)
            let snrIn = estimatedSNR(noisy, speechFrames, silentFrames), snrOut = estimatedSNR(aligned, speechFrames, silentFrames)
            print("[\(config.name)] attenuation limit \(config.limit) dB, post filter beta \(config.beta)")
            print(String(format: "  init %.0f ms; RTF %.4f (%.0fx faster than real time); per 10 ms frame: mean %.3f ms, median %.3f, p99 %.3f, max %.3f (first %.3f)",
                         initMS, total / 1000 / seconds, seconds * 1000 / total, total / Double(times.count),
                         sorted[sorted.count / 2], sorted[Int(Double(sorted.count) * 0.99)], sorted.last!, times[0]))
            print(String(format: "  measured delay %d samples (%.1f ms; wrapper says %d)", delay, Double(delay) / 48, net.latency))
            print(String(format: "  noise-only %6.1f → %6.1f dBFS (%.1f dB less noise); speech %6.1f → %6.1f dBFS",
                         noiseIn, noiseOut, noiseIn - noiseOut, rmsDB(noisy, frames: speechFrames), rmsDB(aligned, frames: speechFrames)))
            print(String(format: "  est. SNR %.1f → %.1f dB (gain %.1f dB); SI-SDR vs clean %.1f → %.1f dB",
                         snrIn, snrOut, snrOut - snrIn,
                         siSDR(noisy, cleanRef, from: 50 * 480), siSDR(aligned, cleanRef, from: 50 * 480)))
        }
        print("\nWrote clean.wav, noisy.wav and enhanced-*.wav to \(dir.path)")
    }

    // MARK: - Signals

    /// Seeded noise, unit-ish level: white, pink (Paul Kellet's filter), and a fan: 87 Hz blade
    /// tone with harmonics, 50/100 Hz motor hum, low-passed rumble, all slowly wobbling.
    static func makeNoise(count: Int, rate: Float) -> [Float] {
        var rng = SplitMix64(seed: 0xDF3)
        var b = [Float](repeating: 0, count: 7)
        var rumble: Float = 0
        let harmonics: [(k: Float, amplitude: Float)] = [(1, 0.5), (2, 0.3), (3, 0.2), (4, 0.1)]
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let w = rng.gaussian()
            b[0] = 0.99886 * b[0] + w * 0.0555179; b[1] = 0.99332 * b[1] + w * 0.0750759
            b[2] = 0.96900 * b[2] + w * 0.1538520; b[3] = 0.86650 * b[3] + w * 0.3104856
            b[4] = 0.55000 * b[4] + w * 0.5329522; b[5] = -0.7616 * b[5] - w * 0.0168980
            let pink = (b[0] + b[1] + b[2] + b[3] + b[4] + b[5] + b[6] + w * 0.5362) * 0.11
            b[6] = w * 0.115926
            rumble = 0.995 * rumble + 0.005 * rng.gaussian() * 8 // one-pole low pass ~40 Hz
            let t = Float(i) / rate
            let wobble = 1 + 0.25 * sin(2 * .pi * 0.7 * t)
            var fan: Float = 0
            for (k, a) in harmonics { fan += a * sin(2 * .pi * 87 * k * t + k) }
            let hum = 0.3 * sin(2 * .pi * 50 * t) + 0.2 * sin(2 * .pi * 100 * t)
            out[i] = 0.35 * w + 1.0 * pink + wobble * (0.8 * fan + 0.6 * rumble) + 0.4 * hum
        }
        return out
    }

    struct SplitMix64 {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func uniform() -> Float { Float(next() >> 40) / Float(1 << 24) }
        mutating func gaussian() -> Float {
            let u1 = max(uniform(), 1e-7), u2 = uniform()
            return sqrt(-2 * log(u1)) * cos(2 * .pi * u2)
        }
    }

    // MARK: - Measures

    static func meanPower(_ x: [Float], frames: [Int]) -> Float {
        var sum: Float = 0
        for f in frames {
            var p: Float = 0
            x.withUnsafeBufferPointer { vDSP_svesq($0.baseAddress! + f * 480, 1, &p, 480) }
            sum += p
        }
        return sum / Float(max(1, frames.count * 480))
    }

    static func rmsDB(_ x: [Float], frames: [Int]) -> Float { 10 * log10(max(meanPower(x, frames: frames), 1e-12)) }

    static func rmsDB(_ x: [Float], _ range: Range<Int>) -> Float {
        var p: Float = 0
        x.withUnsafeBufferPointer { vDSP_measqv($0.baseAddress! + range.lowerBound, 1, &p, vDSP_Length(range.count)) }
        return 10 * log10(max(p, 1e-12))
    }

    /// (speech + noise power − noise power) / noise power, from speech and noise-only frames.
    static func estimatedSNR(_ x: [Float], _ speech: [Int], _ silent: [Int]) -> Float {
        let ps = meanPower(x, frames: speech), pn = max(meanPower(x, frames: silent), 1e-12)
        return 10 * log10(max(ps - pn, 1e-12) / pn)
    }

    /// Scale-invariant SDR of `x` against `ref`, from sample `from` on.
    static func siSDR(_ x: [Float], _ ref: [Float], from: Int) -> Float {
        let count = min(x.count, ref.count) - from
        var dot: Float = 0, rr: Float = 0
        x.withUnsafeBufferPointer { xb in ref.withUnsafeBufferPointer { rb in
            vDSP_dotpr(xb.baseAddress! + from, 1, rb.baseAddress! + from, 1, &dot, vDSP_Length(count))
            vDSP_svesq(rb.baseAddress! + from, 1, &rr, vDSP_Length(count))
        } }
        let a = dot / rr
        var target: Float = 0, error: Float = 0
        for i in from..<(from + count) {
            let t = a * ref[i], e = x[i] - t
            target += t * t; error += e * e
        }
        return 10 * log10(target / max(error, 1e-12))
    }

    /// The lag (0…maxLag) at which `y` best matches `ref` (normalized cross-correlation).
    static func bestDelay(_ y: [Float], _ ref: [Float], maxLag: Int) -> Int {
        let start = 2 * 48_000, length = min(4 * 48_000, ref.count - start - maxLag)
        var best = 0, bestScore: Float = -.infinity
        y.withUnsafeBufferPointer { yb in ref.withUnsafeBufferPointer { rb in
            for lag in 0...maxLag {
                var dot: Float = 0, yy: Float = 0
                vDSP_dotpr(yb.baseAddress! + start + lag, 1, rb.baseAddress! + start, 1, &dot, vDSP_Length(length))
                vDSP_svesq(yb.baseAddress! + start + lag, 1, &yy, vDSP_Length(length))
                let score = dot / sqrt(max(yy, 1e-12))
                if score > bestScore { bestScore = score; best = lag }
            }
        } }
        return best
    }

    // MARK: - Files

    static func readMono(_ url: URL, rate: Int) throws -> [Float] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard file.processingFormat.sampleRate == Double(rate) else { fail("\(url.lastPathComponent) must be \(rate) Hz") }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else { fail("no buffer") }
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }

    static func writeMono(_ samples: [Float], to url: URL, rate: Int) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate), channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        try file.write(from: buffer)
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}
