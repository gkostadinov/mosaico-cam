@preconcurrency import AVFoundation
import CoreAudio
import Foundation

/// The microphone side of the app model: which mic, its filters, and when it runs.
extension AppModel {
    func startMicrophone() {
        audio.onMeters = { [weak self] meters in
            MainActor.assumeIsolated { self?.voiceMeters = meters }
        }
        audioListeners.append(AudioDevices.observeDeviceList { [weak self] in
            MainActor.assumeIsolated { self?.refreshMics() }
        })
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            micAuthorized = true
        case .notDetermined:
            break   // asked when the microphone first has to run
        default:
            micAuthorized = false
        }
        refreshMics()
    }

    func refreshMics() {
        let previous = Set(mics.map(\.id))
        mics = AudioDevices.inputDevices()
        let ids = Set(mics.map(\.id))
        if let newMosaico = mics.first(where: { $0.isMosaico && !previous.contains($0.id) }), preferMosaicoMic,
           !previous.isEmpty || selectedMicID == nil || !ids.contains(selectedMicID ?? "") {
            selectedMicID = newMosaico.id
        } else if selectedMicID == nil || !ids.contains(selectedMicID!) {
            let saved = UserDefaults.standard.string(forKey: Keys.mic)
            let mosaico = mics.first { $0.isMosaico }
            let firstReal = mics.first { !$0.isVirtual } ?? mics.first
            let pick = (preferMosaicoMic ? mosaico?.id : nil) ?? saved.flatMap { ids.contains($0) ? $0 : nil } ?? mosaico?.id ?? firstReal?.id
            if pick != selectedMicID { selectedMicID = pick }
        }
        watchVirtualMic()
        evaluateMicrophone()
    }

    /// Follows "is any app recording MosaicoCam Microphone?".
    private func watchVirtualMic() {
        let device = AudioDevices.deviceID(forUID: VirtualMicConfig.micUID)
        let installed = device != nil && AudioDevices.deviceID(forUID: VirtualMicConfig.feedUID) != nil
        if virtualMicInstalled != installed { virtualMicInstalled = installed }
        let version = VirtualMicInstaller.installedVersion
        if installedMicDriverVersion != version { installedMicDriverVersion = version }
        if let (watched, block) = virtualMicListener, watched != device {
            AudioDevices.removeRunningObserver(watched, block)
            virtualMicListener = nil
        }
        if let device, virtualMicListener == nil {
            virtualMicListener = (device, AudioDevices.observeRunning(device) { [weak self] in
                MainActor.assumeIsolated { self?.evaluateMicrophone() }
            })
        }
        let inUse = device.map(AudioDevices.isRunningSomewhere) ?? false
        if virtualMicInUse != inUse { virtualMicInUse = inUse }
    }

    /// Runs the pipeline while an app records the virtual microphone (or while testing), else stops it,
    /// so the Mac's microphone light is on only when the voice is actually going somewhere.
    func evaluateMicrophone(restart: Bool = false) {
        if let device = virtualMicListener?.0 {
            let inUse = AudioDevices.isRunningSomewhere(device)
            if virtualMicInUse != inUse { virtualMicInUse = inUse }
        }
        let wanted = (virtualMicInUse || micTest) && virtualMicInstalled
        guard wanted, let source = selectedMicID else {
            if audioSource != nil || micState == .starting {
                audioGeneration += 1
                audio.stop()
                audioSource = nil
                micState = .stopped
            }
            return
        }
        guard micAuthorized else {
            requestMicAccess()
            return
        }
        if audioSource != source || restart || { if case .failed = micState { return true } else { return false } }() {
            // Off the main thread: a USB microphone can take a second or more to start.
            audioSource = source
            audioGeneration += 1
            let generation = audioGeneration
            micState = .starting
            audio.start(micUID: source, settings: voice) { [weak self] state in
                MainActor.assumeIsolated {
                    guard let self, self.audioGeneration == generation else { return }
                    self.micState = state
                    if case .running = state {} else { self.audioSource = nil }
                }
            }
        }
    }

    func requestMicAccess() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            micAuthorized = true
            evaluateMicrophone()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    self.micAuthorized = granted
                    if granted {
                        self.evaluateMicrophone()
                    } else {
                        self.micState = .failed("Microphone access denied. Allow MosaicoCam in System Settings → Privacy & Security → Microphone.")
                    }
                }
            }
        default:
            micState = .failed("Microphone access denied. Allow MosaicoCam in System Settings → Privacy & Security → Microphone.")
        }
    }

    func resetVoice() { voice = .default }

    /// The driver inside this app differs from the installed one.
    var micDriverUpdateAvailable: Bool {
        guard let bundled = VirtualMicInstaller.bundledVersion else { return false }
        return virtualMicInstalled && installedMicDriverVersion != bundled
    }

    /// Installs (or with `remove`, uninstalls) the microphone driver; macOS asks for an admin password.
    func installVirtualMic(remove: Bool = false) {
        audioGeneration += 1
        audio.stop()
        audioSource = nil
        micState = .stopped
        micInstalling = true
        micInstallMessage = nil
        VirtualMicInstaller.run(remove: remove) { [weak self] message in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.micInstalling = false
                self.micInstallMessage = message
                self.virtualMicListener = nil   // Core Audio restarted: its objects are new
                self.refreshMics()
            }
        }
    }

    var micStatusText: String {
        if !virtualMicInstalled {
            return "The “\(VirtualMicConfig.micName)” driver isn't installed yet."
        }
        switch micState {
        case .starting: return "Starting the microphone…"
        case .failed(let message): return message
        case .running:
            let name = mics.first { $0.id == audioSource }?.name ?? "the microphone"
            return virtualMicInUse ? "Filtering \(name) into “\(VirtualMicConfig.micName)”" : "Testing \(name) (no app is recording it)"
        case .stopped:
            return selectedMicID == nil ? "No microphone connected" : "Starts when an app records “\(VirtualMicConfig.micName)”"
        }
    }
}
