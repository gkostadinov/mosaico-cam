@preconcurrency import AVFoundation
import AppKit
import CoreAudio
import UniformTypeIdentifiers
import Foundation
import Observation
import VideoToolbox

/// The app's state: camera selection, filter and upscale settings, live stats and the
/// virtual camera. Owns the capture → processing → output chain.
@MainActor
@Observable
final class AppModel {
    var devices: [CameraDevice] = []
    var selectedDeviceID: String? {
        didSet {
            guard oldValue != selectedDeviceID else { return }
            UserDefaults.standard.set(selectedDeviceID, forKey: Keys.device)
            startCamera()
        }
    }
    var cameraStatus = "Looking for cameras…"
    /// When the selected camera last opened (to tell "starting" from "opened but sends nothing").
    var cameraOpenedAt: Date?
    var cameraAuthorized = false
    var preferMosaico = true {
        didSet { UserDefaults.standard.set(preferMosaico, forKey: Keys.preferMosaico) }
    }

    var settings: FilterSettings {
        didSet {
            processor.update(settings: settings)
            preview.mirrored = settings.mirrorPreview
            save(settings, key: Keys.filters)
        }
    }
    var upscale: UpscaleSettings {
        didSet {
            processor.update(upscale: upscale.configuration())
            frameGenerator.setEnabled(upscale.frameGeneration)
            save(upscale, key: Keys.upscale)
            refreshAppleModelStatus()
        }
    }
    var compare = false {
        didSet { processor.setCompare(compare) }
    }

    // Microphone: the board's (or another) mic, filtered into the "MosaicoCam Microphone".
    var mics: [MicDevice] = []
    var selectedMicID: String? {
        didSet {
            guard oldValue != selectedMicID else { return }
            UserDefaults.standard.set(selectedMicID, forKey: Keys.mic)
            evaluateMicrophone(restart: true)
        }
    }
    var preferMosaicoMic = true {
        didSet { UserDefaults.standard.set(preferMosaicoMic, forKey: Keys.preferMosaicoMic) }
    }
    var voice: VoiceSettings {
        didSet {
            audio.update(settings: voice)
            save(voice, key: Keys.voice)
        }
    }
    /// Runs the microphone with no app recording it, to try the filters and watch the meters.
    var micTest = false {
        didSet { evaluateMicrophone() }
    }
    var voiceMeters = VoiceMeters()
    var micState: AudioPipeline.State = .stopped
    var micAuthorized = false
    var virtualMicInstalled = false
    /// An app is recording "MosaicoCam Microphone".
    var virtualMicInUse = false
    /// Sends silence to "MosaicoCam Microphone" (not saved: every launch starts unmuted).
    var micMuted = false {
        didSet { audio.setMuted(micMuted) }
    }
    var micInstalling = false
    var micInstallMessage: String?

    var stats = ProcessingStats()
    var models: [ModelCatalog.Entry] = []
    var sinkState: VirtualCameraSink.State = .searching
    var appleModelStatus = ""
    var appleModelDownloading = false
    var lastSnapshot: URL?

    let extensionManager = ExtensionManager()
    let preview = PreviewRenderer()

    @ObservationIgnored private let capture = CameraCapture()
    @ObservationIgnored private let testPattern = TestPatternSource()
    @ObservationIgnored private let frameGenerator = FrameGenerator()
    @ObservationIgnored private let processor: FrameProcessor
    @ObservationIgnored private let sink = VirtualCameraSink()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored let audio = AudioPipeline()
    @ObservationIgnored var audioListeners: [AudioObjectPropertyListenerBlock] = []
    @ObservationIgnored var virtualMicListener: (AudioObjectID, AudioObjectPropertyListenerBlock)?
    @ObservationIgnored var audioSource: String?
    @ObservationIgnored var audioGeneration = 0
    /// Keeps App Nap away: during a call MosaicoCam sits behind the call app, and a napping app
    /// gets its threads moved to slow cores (the voice filter took ten times longer).
    @ObservationIgnored private var activity: NSObjectProtocol?
    /// The driver version installed in /Library/Audio/Plug-Ins/HAL (read when devices change).
    var installedMicDriverVersion: String?

    enum Keys {
        static let filters = "filters.v1"
        static let upscale = "upscale.v1"
        static let device = "device"
        static let preferMosaico = "preferMosaico"
        static let mic = "mic"
        static let preferMosaicoMic = "preferMosaicoMic"
        static let voice = "voice.v1"
    }

    init() {
        let defaults = UserDefaults.standard
        let loadedSettings = Self.load(FilterSettings.self, key: Keys.filters) ?? .default
        var loadedUpscale = Self.load(UpscaleSettings.self, key: Keys.upscale) ?? UpscaleSettings()
        let discovered = ModelCatalog.discover()
        if loadedUpscale.modelPath.map({ path in !discovered.contains { $0.url.path == path } }) ?? true {
            loadedUpscale.modelPath = Self.defaultModel(in: discovered)?.url.path
        }
        // No converted models (a release download): MetalFX, which needs none.
        if loadedUpscale.engine == .coreML && discovered.isEmpty {
            loadedUpscale.engine = .metalFX
        }
        models = discovered
        settings = loadedSettings
        upscale = loadedUpscale
        preferMosaico = defaults.object(forKey: Keys.preferMosaico) as? Bool ?? true
        voice = Self.load(VoiceSettings.self, key: Keys.voice) ?? .default
        preferMosaicoMic = defaults.object(forKey: Keys.preferMosaicoMic) as? Bool ?? true
        processor = FrameProcessor(upscale: loadedUpscale.configuration())
        processor.update(settings: loadedSettings)
        preview.mirrored = loadedSettings.mirrorPreview

        wirePipeline()
        observeDevices()
        refreshAppleModelStatus()
        extensionManager.refresh()
        sink.start()
        requestCameraAccess()
        startMicrophone()
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Live camera and microphone processing")
    }

    // MARK: Pipeline

    private func wirePipeline() {
        let processor = self.processor
        let sink = self.sink
        let preview = self.preview
        let generator = frameGenerator
        capture.onFrame = { pixelBuffer, time in
            generator.submit(pixelBuffer, time: time)
        }
        testPattern.onFrame = { pixelBuffer, time in
            generator.submit(pixelBuffer, time: time)
        }
        generator.onFrame = { pixelBuffer, time in
            processor.submit(pixelBuffer, time: time)
        }
        generator.setEnabled(upscale.frameGeneration)
        capture.onInterruption = { [weak self] message in
            self?.cameraStatus = message
        }
        processor.onPreviewFrame = { pixelBuffer, time in
            preview.enqueue(pixelBuffer, time: time)
        }
        processor.onOutputFrame = { pixelBuffer, time in
            sink.send(pixelBuffer, time: time)
        }
        processor.onStats = { [weak self] stats in
            DispatchQueue.main.async {
                guard let self else { return }
                var stats = stats
                stats.frameGeneration = self.frameGenerator.statusText()
                self.stats = stats
                self.adaptModelSize(to: stats)
            }
        }
        sink.onStateChange = { [weak self] state in
            self?.sinkState = state
            if state == .connected { self?.relaunchSuggested = false }
        }
        extensionManager.onActivated = { [weak self] in
            self?.sink.refresh()
            self?.scheduleRelaunchHint()
        }
        extensionManager.onRequestCompleted = { [weak self] in
            self?.relaunchIfCameraUnreachable()
        }
    }

    // MARK: Cameras

    private func requestCameraAccess() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            cameraAuthorized = true
            refreshDevices()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    self.cameraAuthorized = granted
                    if granted {
                        self.refreshDevices()
                    } else {
                        self.cameraStatus = "Camera access denied. Allow MosaicoCam in System Settings → Privacy & Security → Camera."
                    }
                }
            }
        default:
            cameraStatus = "Camera access denied. Allow MosaicoCam in System Settings → Privacy & Security → Camera."
        }
    }

    private func observeDevices() {
        let center = NotificationCenter.default
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshDevices()
                    // The MosaicoCam camera itself appearing is also a device connection.
                    self?.sink.refresh()
                }
            })
        }
    }

    func refreshDevices() {
        guard cameraAuthorized else { return }
        let previous = Set(devices.map(\.id))
        devices = CameraCapture.availableDevices() + [TestPatternSource.device]
        let ids = Set(devices.map(\.id))
        let newMosaico = devices.first { $0.isMosaico && !previous.contains($0.id) }

        if let newMosaico, preferMosaico, selectedDeviceID != newMosaico.id {
            selectedDeviceID = newMosaico.id
        } else if let selected = selectedDeviceID, ids.contains(selected) {
            if previous.isEmpty { startCamera() }
        } else {
            let saved = UserDefaults.standard.string(forKey: Keys.device)
            let mosaico = devices.first { $0.isMosaico }
            let firstReal = devices.first { $0.id != TestPatternSource.deviceID && !$0.isVirtual }
                ?? devices.first { $0.id != TestPatternSource.deviceID }
            let pick = (preferMosaico ? mosaico?.id : nil) ?? (saved.flatMap { ids.contains($0) ? $0 : nil }) ?? mosaico?.id ?? firstReal?.id ?? devices.first?.id
            if pick != selectedDeviceID {
                selectedDeviceID = pick
            } else if pick == nil {
                capture.stop()
                cameraStatus = "No camera connected. Turn on Tools → Webcam on the ESP-Mosaico board."
            }
        }
    }

    private func startCamera() {
        guard let id = selectedDeviceID else {
            capture.stop()
            testPattern.stop()
            cameraStatus = "No camera selected"
            return
        }
        if id == TestPatternSource.deviceID {
            capture.stop()
            testPattern.start()
            cameraStatus = "Test pattern: 1280×720 @ 25 fps"
            return
        }
        testPattern.stop()
        cameraStatus = "Opening camera…"
        cameraOpenedAt = nil
        capture.start(deviceID: id) { [weak self] result in
            MainActor.assumeIsolated {
                switch result {
                case .success(let description):
                    self?.cameraStatus = description
                    self?.cameraOpenedAt = Date()
                case .failure(let error): self?.cameraStatus = error.localizedDescription
                }
            }
        }
    }

    // MARK: Models

    func reloadModels() {
        models = ModelCatalog.discover()
        if upscale.modelPath.map({ path in !models.contains { $0.url.path == path } }) ?? true {
            upscale.modelPath = Self.defaultModel(in: models)?.url.path
        }
    }

    private static func defaultModel(in models: [ModelCatalog.Entry]) -> ModelCatalog.Entry? {
        models.first { $0.family == "rt4ksr-x3" && $0.inputSize.height == 720 }
            ?? models.first { $0.family == "spanv2-x4" && $0.inputSize.height == 540 }
            ?? models.first
    }

    /// Models that could not keep up with the camera in this session; auto sizing avoids them.
    @ObservationIgnored private var tooSlowModels: Set<String> = []
    @ObservationIgnored private var slowSince: Date?

    /// With “Match model size to camera”: use the selected family's largest input that the
    /// camera picture actually fills, and step down a size if it can't keep the camera's frame rate.
    private func adaptModelSize(to stats: ProcessingStats) {
        guard upscale.engine == .coreML, upscale.matchModelToCamera, stats.cameraSize.height > 0,
              let current = models.first(where: { $0.url.path == upscale.modelPath }) else {
            slowSince = nil
            return
        }
        let family = models.filter { $0.family == current.family }.sorted { $0.inputSize.height < $1.inputSize.height }
        var camera = stats.cameraSize
        if settings.rotation == .right || settings.rotation == .left { camera = CGSize(width: camera.height, height: camera.width) }
        let pictureHeight = (settings.framing == .fill ? min(camera.height, camera.width * 9 / 16) : camera.height) / settings.zoom

        // Too slow? Remember it and step down.
        let target = min(stats.cameraFPS, Double(VirtualCameraConfig.defaultFrameRate))
        if target > 10, stats.outputFPS < target * 0.9 {
            if slowSince == nil { slowSince = Date() }
            if let since = slowSince, Date().timeIntervalSince(since) > 3,
               let smaller = family.last(where: { $0.inputSize.height < current.inputSize.height }) {
                tooSlowModels.insert(current.url.path)
                slowSince = nil
                upscale.modelPath = smaller.url.path
            }
            return
        }
        slowSince = nil
        let fitting = family.filter { $0.inputSize.height <= pictureHeight + 1 && !tooSlowModels.contains($0.url.path) }
        if let best = fitting.last ?? family.first, best.url.path != current.url.path,
           best.inputSize.height < current.inputSize.height || !tooSlowModels.contains(best.url.path) {
            upscale.modelPath = best.url.path
        }
    }

    func refreshAppleModelStatus() {
        guard VTSuperResolutionUpscaler.isSupported else {
            appleModelStatus = "Not supported on this Mac"
            return
        }
        switch VTSuperResolutionUpscaler.modelStatus(inputHeight: upscale.appleSRInputHeight) {
        case .ready: appleModelStatus = "Model ready"
        case .downloading: appleModelStatus = "Model downloading…"
        case .downloadRequired: appleModelStatus = "Model not downloaded"
        default: appleModelStatus = "Unavailable for this size"
        }
    }

    func downloadAppleModel() {
        appleModelDownloading = true
        appleModelStatus = "Downloading model…"
        VTSuperResolutionUpscaler.downloadModel(inputHeight: upscale.appleSRInputHeight) { error in
            DispatchQueue.main.async {
                self.appleModelDownloading = false
                if let error {
                    self.appleModelStatus = "Download failed: \(error.localizedDescription)"
                } else {
                    self.refreshAppleModelStatus()
                    // Rebuild the engine now that the model exists.
                    self.processor.update(upscale: UpscaleConfiguration(engine: .lanczos, outputSize: self.upscale.outputSize))
                    self.processor.update(upscale: self.upscale.configuration())
                }
            }
        }
    }

    // MARK: Relaunch after extension changes

    /// True when the camera extension is active but this process can't see its device.
    var relaunchSuggested = false
    @ObservationIgnored private let launchedAfterExtensionChange = CommandLine.arguments.contains("--relaunched")

    private func scheduleRelaunchHint() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self else { return }
            if case .active = self.extensionManager.status {
                self.relaunchSuggested = self.sinkState != .connected
            } else {
                self.relaunchSuggested = false
            }
        }
    }

    private func relaunchIfCameraUnreachable() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.sinkState != .connected, !self.launchedAfterExtensionChange else { return }
            self.relaunch()
        }
    }

    /// Restarts the app so CoreMediaIO picks up a newly activated or updated camera extension.
    func relaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 2; /usr/bin/open -n \"$0\" --args --relaunched", Bundle.main.bundleURL.path]
        try? task.run()
        // terminate can be put off (an open sheet, a pending reply): never leave two copies running.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { exit(0) }
        NSApplication.shared.terminate(nil)
    }

    // MARK: Actions

    func saveSnapshot() {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
        let directory = pictures.appendingPathComponent("MosaicoCam/\(formatter.string(from: Date()))", isDirectory: true)
        processor.requestSnapshot(into: directory)
        lastSnapshot = directory
    }

    func chooseBackgroundImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a background picture"
        if panel.runModal() == .OK, let url = panel.url {
            settings.backgroundImagePath = url.path
            settings.background = .image
        }
    }

    func resetFilters() {
        let mirrorPreview = settings.mirrorPreview
        settings = .default
        settings.mirrorPreview = mirrorPreview
    }

    // MARK: Persistence

    func save<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private static func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
