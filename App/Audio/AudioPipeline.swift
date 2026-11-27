@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import Synchronization

/// A single-producer, single-consumer ring of floats, safe between a Core Audio IO thread and
/// another thread without locks.
final class FloatRing: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<Float>
    private let capacity: Int
    private let written = Atomic<Int>(0)   // total samples ever written
    private let read = Atomic<Int>(0)      // total samples ever read

    init(capacity: Int) {
        self.capacity = capacity
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
    }

    deinit { storage.deallocate() }

    var count: Int { written.load(ordering: .acquiring) - read.load(ordering: .acquiring) }

    /// Writes what fits; returns how many samples were written.
    @discardableResult
    func write(_ data: UnsafePointer<Float>, _ n: Int) -> Int {
        let w = written.load(ordering: .relaxed)
        let free = capacity - (w - read.load(ordering: .acquiring))
        let m = min(n, free)
        for i in 0..<m { storage[(w + i) % capacity] = data[i] }
        written.store(w + m, ordering: .releasing)
        return m
    }

    /// Reads up to n samples; returns how many were read.
    @discardableResult
    func read(_ out: UnsafeMutablePointer<Float>, _ n: Int) -> Int {
        let r = read.load(ordering: .relaxed)
        let m = min(n, written.load(ordering: .acquiring) - r)
        for i in 0..<m { out[i] = storage[(r + i) % capacity] }
        read.store(r + m, ordering: .releasing)
        return m
    }

    /// Drops up to n samples (consumer side).
    func skip(_ n: Int) {
        let r = read.load(ordering: .relaxed)
        read.store(r + min(n, written.load(ordering: .acquiring) - r), ordering: .releasing)
    }

    /// Empties the ring (consumer side).
    func drain() { read.store(written.load(ordering: .acquiring), ordering: .releasing) }
}

/// Microphone → filters → "MosaicoCam Microphone".
///
/// The chosen microphone's IOProc copies its first channel into `captured`; a filter thread
/// turns it into 48 kHz 10 ms frames and runs `VoiceChain`; the feed device's IOProc plays the
/// result into the virtual microphone, where apps record it. The microphone and the feed run on
/// different clocks, so the feed keeps its buffer near 20 ms by dropping or repeating a single
/// sample now and then (inaudible; it covers clock differences up to 0.1 %).
final class AudioPipeline: @unchecked Sendable {
    enum State: Equatable, Sendable {
        case stopped
        case starting
        case running(source: String)
        case failed(String)
    }

    /// Starting and stopping Core Audio devices can block for a second or more (a USB microphone
    /// waking up), so both run here, never on the main thread.
    private let control = DispatchQueue(label: "mosaicocam.audio.control", qos: .userInitiated)

    /// On the main queue, about 10 times a second while running.
    var onMeters: (@Sendable (VoiceMeters) -> Void)?

    private let lock = NSLock()
    private var pendingSettings: VoiceSettings?
    private var settings = VoiceSettings()

    private var inputDevice = AudioObjectID(kAudioObjectUnknown)
    private var feedDevice = AudioObjectID(kAudioObjectUnknown)
    private var inputProc: AudioDeviceIOProcID?
    private var feedProc: AudioDeviceIOProcID?
    private var thread: Thread?
    private let running = Atomic<Bool>(false)
    private let wake = DispatchSemaphore(value: 0)

    private let captured = FloatRing(capacity: 48_000)   // 1 s at the microphone's rate
    private let filtered = FloatRing(capacity: 48_000)
    private let target = 960                              // feed buffer: 20 ms
    private let primed = Atomic<Bool>(false)
    private let underruns = Atomic<Int>(0)
    private let muted = Atomic<Bool>(false)
    private var driftPhase = 0                            // feed thread only

    deinit { stopNow() }

    func setMuted(_ on: Bool) { muted.store(on, ordering: .relaxed) }

    func update(settings: VoiceSettings) {
        lock.lock()
        pendingSettings = settings
        lock.unlock()
    }

    /// Starts capturing `micUID` into the virtual microphone, off the main thread; `completion`
    /// gets the resulting state on the main queue.
    func start(micUID: String, settings: VoiceSettings, completion: @escaping @Sendable (State) -> Void) {
        control.async {
            let state = self.startNow(micUID: micUID, settings: settings)
            DispatchQueue.main.async { completion(state) }
        }
    }

    /// Stops it, off the main thread.
    func stop() {
        control.async { self.stopNow() }
    }

    private func startNow(micUID: String, settings: VoiceSettings) -> State {
        stopNow()
        guard let mic = AudioDevices.deviceID(forUID: micUID) else { return .failed("The microphone is not connected") }
        guard let feed = AudioDevices.deviceID(forUID: VirtualMicConfig.feedUID) else {
            return .failed("The MosaicoCam Microphone driver is not installed")
        }
        inputDevice = mic
        feedDevice = feed
        update(settings: settings)
        captured.drain()
        filtered.drain()
        primed.store(false, ordering: .relaxed)
        underruns.store(0, ordering: .relaxed)
        running.store(true, ordering: .releasing)

        let inputRate = AudioDevices.nominalRate(mic)
        let chain = VoiceChain()
        let thread = Thread { [weak self] in self?.filterLoop(chain: chain, inputRate: inputRate) }
        thread.name = "MosaicoCam voice filters"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        thread.start()

        // The microphone: its first channel into `captured`.
        var status = AudioDeviceCreateIOProcIDWithBlock(&inputProc, mic, nil) { [captured, wake] _, input, _, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let buffer = list.first, let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { return }
            let channels = Int(max(1, buffer.mNumberChannels))
            let frames = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size / channels
            if channels == 1 {
                captured.write(data, frames)
            } else {
                withUnsafeTemporaryAllocation(of: Float.self, capacity: frames) { mono in
                    for i in 0..<frames { mono[i] = data[i * channels] }
                    captured.write(mono.baseAddress!, frames)
                }
            }
            wake.signal()
        }
        guard status == noErr, AudioDeviceStart(mic, inputProc) == noErr else {
            stopNow()
            return .failed("Couldn't open the microphone (\(status))")
        }

        // The feed: 20 ms of filtered voice ahead, nudged to stay there.
        status = AudioDeviceCreateIOProcIDWithBlock(&feedProc, feed, nil) { [weak self] _, _, _, output, _ in
            guard let self else { return }
            let list = UnsafeMutableAudioBufferListPointer(output)
            for buffer in list {
                guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let channels = Int(max(1, buffer.mNumberChannels))
                let frames = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size / channels
                if channels == 1 {
                    self.feed(data, frames)
                } else {
                    withUnsafeTemporaryAllocation(of: Float.self, capacity: frames) { mono in
                        self.feed(mono.baseAddress!, frames)
                        for i in 0..<frames { for c in 0..<channels { data[i * channels + c] = mono[i] } }
                    }
                }
                break   // one stream
            }
        }
        guard status == noErr, AudioDeviceStart(feed, feedProc) == noErr else {
            stopNow()
            return .failed("Couldn't open the MosaicoCam Microphone feed (\(status))")
        }
        return .running(source: micUID)
    }

    private func stopNow() {
        running.store(false, ordering: .releasing)
        wake.signal()
        if let inputProc {
            AudioDeviceStop(inputDevice, inputProc)
            AudioDeviceDestroyIOProcID(inputDevice, inputProc)
            self.inputProc = nil
        }
        if let feedProc {
            AudioDeviceStop(feedDevice, feedProc)
            AudioDeviceDestroyIOProcID(feedDevice, feedProc)
            self.feedProc = nil
        }
        thread = nil
    }

    /// The feed's IO thread: n samples out of `filtered`, silence until 20 ms are buffered.
    private func feed(_ out: UnsafeMutablePointer<Float>, _ n: Int) {
        if !primed.load(ordering: .relaxed) {
            if filtered.count < target {
                out.update(repeating: 0, count: n)
                return
            }
            primed.store(true, ordering: .relaxed)
        }
        // Drift: drop or repeat one sample in every 1000 while the buffer is off by > 5 ms.
        let level = filtered.count
        driftPhase += n
        if driftPhase >= 1000 {
            driftPhase -= 1000
            if level > target + 240 {
                filtered.skip(1)
            } else if level < target - 240, level > 0 {
                let got = filtered.read(out, 1)
                if got == 1, n > 1 {
                    out[1] = out[0]
                    let more = filtered.read(out + 2, n - 2)
                    if more < n - 2 { underrun(out + 2 + more, n - 2 - more) }
                    return
                }
            }
        }
        let got = filtered.read(out, n)
        if got < n { underrun(out + got, n - got) }
    }

    private func underrun(_ out: UnsafeMutablePointer<Float>, _ n: Int) {
        out.update(repeating: 0, count: n)
        underruns.add(1, ordering: .relaxed)
        primed.store(false, ordering: .relaxed)   // build the 20 ms back up
    }

    // MARK: Filter thread

    private func filterLoop(chain: VoiceChain, inputRate: Double) {
        let frame = VoiceChain.frame
        var meters = VoiceMeters()
        var lastMeters = Date()
        var processSeconds = 0.0, processFrames = 0
        let converter = inputRate != VirtualMicConfig.sampleRate && inputRate > 0
            ? Resampler(from: inputRate, to: VirtualMicConfig.sampleRate) : nil
        var pending = [Float]()            // 48 kHz samples waiting to fill a frame
        pending.reserveCapacity(frame * 4)
        let chunk = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
        let work = UnsafeMutablePointer<Float>.allocate(capacity: frame)
        defer { chunk.deallocate(); work.deallocate() }

        while running.load(ordering: .acquiring) {
            _ = wake.wait(timeout: .now() + .milliseconds(50))
            lock.lock()
            if let new = pendingSettings {
                settings = new
                pendingSettings = nil
                lock.unlock()
                chain.apply(new)
            } else {
                lock.unlock()
            }

            while true {
                let got = captured.read(chunk, 4096)
                if got == 0 { break }
                if let converter {
                    converter.convert(chunk, got, into: &pending)
                } else {
                    pending.append(contentsOf: UnsafeBufferPointer(start: chunk, count: got))
                }
            }
            var consumed = 0
            while pending.count - consumed >= frame {
                pending.withUnsafeBufferPointer { p in work.update(from: p.baseAddress! + consumed, count: frame) }
                consumed += frame
                let t0 = DispatchTime.now().uptimeNanoseconds
                chain.process(work, meters: &meters)
                if muted.load(ordering: .relaxed) {
                    work.update(repeating: 0, count: frame)
                    meters.output = -120
                }
                processSeconds += Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
                processFrames += 1
                if filtered.write(work, frame) < frame {
                    filtered.skip(frame)   // the feed stopped taking it: keep the newest
                    filtered.write(work, frame)
                }
            }
            if consumed > 0 { pending.removeFirst(consumed) }

            if Date().timeIntervalSince(lastMeters) > 0.1, let onMeters {
                lastMeters = Date()
                meters.processMs = processFrames > 0 ? Float(processSeconds / Double(processFrames) * 1000) : 0
                meters.note = chain.suppressorError
                meters.underruns = underruns.load(ordering: .relaxed)
                processSeconds = 0
                processFrames = 0
                let snapshot = meters
                DispatchQueue.main.async { onMeters(snapshot) }
            }
        }
    }
}

/// Sample-rate conversion for microphones that don't run at 48 kHz, with AVAudioConverter.
private final class Resampler {
    private let converter: AVAudioConverter
    private let inFormat: AVAudioFormat
    private let outFormat: AVAudioFormat

    init?(from: Double, to: Double) {
        guard let i = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: from, channels: 1, interleaved: false),
              let o = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: to, channels: 1, interleaved: false),
              let c = AVAudioConverter(from: i, to: o) else { return nil }
        inFormat = i
        outFormat = o
        converter = c
    }

    func convert(_ data: UnsafePointer<Float>, _ n: Int, into out: inout [Float]) {
        guard let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(n)) else { return }
        input.frameLength = AVAudioFrameCount(n)
        input.floatChannelData![0].update(from: data, count: n)
        let capacity = AVAudioFrameCount(Double(n) * outFormat.sampleRate / inFormat.sampleRate) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
        var given = false
        converter.convert(to: output, error: nil) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return input
        }
        out.append(contentsOf: UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
    }
}
