import Darwin
import Foundation

/// DeepFilterNet 3 (Hendrik Schröter et al., https://github.com/Rikorose/DeepFilterNet,
/// MIT/Apache-2.0): full-band 48 kHz neural speech enhancement through libDF's C API.
///
/// `scripts/build_deepfilternet.sh` builds `libdeepfilter.dylib` and the app's build phase embeds it
/// in Contents/Frameworks with the model (`DeepFilterNet3_onnx.tar.gz`) in Resources. The dylib is
/// opened with `dlopen` on first use, so the app builds and runs without it: check `isAvailable`
/// (or let `init` fail) and fall back to something else.
///
/// Audio: 48 kHz mono `Float` samples in [-1, 1] (Core Audio's native float scaling; no 16-bit
/// scaling as RNNoise wants), `frameLength` (480 = 10 ms) samples per call. Other rates must be
/// resampled first.
///
/// Latency: `latency` samples (1440 = 30 ms) of algorithmic delay, i.e. the STFT's window overlap
/// (960-sample window, 480 hop) plus the network's two frames of look-ahead. The output of a
/// call belongs to input that went in `latency` samples earlier. Collecting the caller's audio
/// into 480-sample frames adds up to one more frame on top.
///
/// Cost: `init` reads and optimizes the model (tens to hundreds of ms; don't create one on a
/// real-time thread). `process` takes well under the 10 ms budget on Apple silicon but
/// allocates inside the inference engine, so call it from a processing thread fed by a ring
/// buffer rather than from a Core Audio I/O callback. One instance keeps per-stream state (the
/// network is recurrent): use one per audio stream, from one thread at a time.
///
/// libDF aborts the process on internal errors (a Rust panic can't cross the C boundary), so
/// this wrapper checks the model file before loading it and keeps NaN/inf out of the network.
final class DeepFilterNet {
    static let sampleRate = 48_000
    static let libraryFileName = "libdeepfilter.dylib"
    static let modelFileName = "DeepFilterNet3_onnx.tar.gz"

    /// The dylib loads and the default model is present.
    static var isAvailable: Bool { unavailableReason == nil }

    /// Why DeepFilterNet can't be used (for logs or the UI); nil when it can.
    static var unavailableReason: String? {
        if let error = Library.loaded.error { return error }
        if defaultModelURL == nil { return "\(modelFileName) isn't in the app (run scripts/build_deepfilternet.sh and rebuild)" }
        return nil
    }

    /// The model in the app's Resources, or next to the executable (command-line tools).
    static var defaultModelURL: URL? {
        let candidates = [
            Bundle.main.resourceURL?.appendingPathComponent(modelFileName),
            Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent(modelFileName),
        ]
        return candidates.compactMap { $0 }.first { FileManager.default.isReadableFile(atPath: $0.path) }
    }

    /// Samples per call (the model's hop): 480 at 48 kHz.
    let frameLength: Int
    /// Algorithmic delay in samples: 1440 (30 ms at 48 kHz) for DeepFilterNet3.
    let latency: Int

    private let lib: Library
    private let state: OpaquePointer
    private let scratch: UnsafeMutablePointer<Float>

    /// Loads the model. `attenuationLimitDB` is the most it may turn noise down (100 or more:
    /// no limit; about 6–20 dB keeps some room tone). nil when the dylib or the model is missing.
    init?(attenuationLimitDB: Float = 100, modelURL: URL? = nil) {
        guard let lib = Library.loaded.library,
              let model = modelURL ?? Self.defaultModelURL,
              Self.looksLikeModel(model) else { return nil }
        let created = model.withUnsafeFileSystemRepresentation { path -> OpaquePointer? in
            guard let path else { return nil }
            return lib.create(path, attenuationLimitDB)
        }
        guard let state = created else { return nil }
        let length = lib.getFrameLength(state)
        guard length > 0 else { lib.free(state); return nil }
        self.lib = lib
        self.state = state
        frameLength = length
        // STFT overlap (window 2 hops − 1 hop) + 2 hops of look-ahead (DeepFilterNet3's config.ini).
        latency = 3 * length
        scratch = .allocate(capacity: length)
        scratch.initialize(repeating: 0, count: length)
    }

    deinit {
        lib.free(state)
        scratch.deallocate()
    }

    /// The most it may attenuate, in dB (100 or more: no limit). Takes effect on the next frame.
    func setAttenuationLimit(_ dB: Float) { lib.setAttenuationLimit(state, dB) }

    /// The post filter's strength: 0 turns it off (the default); about 0.02–0.05 removes more
    /// residual noise between words at some cost to the voice.
    func setPostFilterBeta(_ beta: Float) { lib.setPostFilterBeta(state, max(0, beta)) }

    /// Enhances one frame of `frameLength` samples. `input` and `output` may be the same buffer.
    /// Returns the network's local SNR estimate for the frame in dB: about −15 (noise or
    /// silence) to 35 (clean speech).
    @discardableResult
    func process(_ input: UnsafePointer<Float>, _ output: UnsafeMutablePointer<Float>) -> Float {
        let n = frameLength
        var source = UnsafeMutablePointer(mutating: input) // libDF only reads it
        let overlaps = UnsafeRawPointer(input) < UnsafeRawPointer(output + n)
            && UnsafeRawPointer(output) < UnsafeRawPointer(input + n)
        var finite = true
        for i in 0..<n where !input[i].isFinite { finite = false; break }
        if overlaps || !finite {
            for i in 0..<n { scratch[i] = input[i].isFinite ? input[i] : 0 }
            source = scratch
        }
        return lib.processFrame(state, source, output)
    }

    /// libDF aborts on a model it can't open, so check for a readable gzip file first.
    private static func looksLikeModel(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        guard let magic = try? file.read(upToCount: 2) else { return false }
        return magic == Data([0x1F, 0x8B])
    }
}

/// libdeepfilter.dylib, opened once and kept open for the life of the process.
private final class Library: @unchecked Sendable {
    typealias Create = @convention(c) (UnsafePointer<CChar>, Float) -> OpaquePointer?
    // libDF after v0.5.6 adds a log level (NULL: no logging); it also exports df_next_log_msg.
    typealias CreateWithLogLevel = @convention(c) (UnsafePointer<CChar>, Float, UnsafePointer<CChar>?) -> OpaquePointer?
    typealias GetFrameLength = @convention(c) (OpaquePointer) -> Int
    typealias SetFloat = @convention(c) (OpaquePointer, Float) -> Void
    typealias ProcessFrame = @convention(c) (OpaquePointer, UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>) -> Float
    typealias Free = @convention(c) (OpaquePointer) -> Void

    static let loaded: (library: Library?, error: String?) = {
        do { return (try Library(), nil) } catch { return (nil, "\(error)") }
    }()

    let create: (UnsafePointer<CChar>, Float) -> OpaquePointer?
    let getFrameLength: GetFrameLength
    let setAttenuationLimit: SetFloat
    let setPostFilterBeta: SetFloat
    let processFrame: ProcessFrame
    let free: Free

    private struct LoadError: Error, CustomStringConvertible { let description: String }

    private init() throws {
        let candidates = [
            Bundle.main.privateFrameworksURL?.appendingPathComponent(DeepFilterNet.libraryFileName),
            Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent(DeepFilterNet.libraryFileName),
        ].compactMap { $0 }
        guard let url = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw LoadError(description: "\(DeepFilterNet.libraryFileName) isn't in the app (run scripts/build_deepfilternet.sh and rebuild)")
        }
        guard let handle = dlopen(url.path, RTLD_NOW | RTLD_LOCAL) else {
            throw LoadError(description: "Couldn't load \(url.lastPathComponent): \(dlerror().map { String(cString: $0) } ?? "unknown error")")
        }
        func symbol<T>(_ name: String, as _: T.Type) throws -> T {
            guard let pointer = dlsym(handle, name) else {
                throw LoadError(description: "\(url.lastPathComponent) has no \(name)")
            }
            return unsafeBitCast(pointer, to: T.self)
        }
        if dlsym(handle, "df_next_log_msg") != nil {
            let createWithLogLevel = try symbol("df_create", as: CreateWithLogLevel.self)
            create = { path, limit in createWithLogLevel(path, limit, nil) }
        } else {
            let create = try symbol("df_create", as: Create.self)
            self.create = { path, limit in create(path, limit) }
        }
        getFrameLength = try symbol("df_get_frame_length", as: GetFrameLength.self)
        setAttenuationLimit = try symbol("df_set_atten_lim", as: SetFloat.self)
        setPostFilterBeta = try symbol("df_set_post_filter_beta", as: SetFloat.self)
        processFrame = try symbol("df_process_frame", as: ProcessFrame.self)
        free = try symbol("df_free", as: Free.self)
        // Never dlclose: Rust libraries keep thread-local state and can't be unloaded safely.
    }
}
