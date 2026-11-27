import CoreAudio
import Foundation

/// A microphone the user can pick (a Core Audio input device).
struct MicDevice: Identifiable, Hashable, Sendable {
    let id: String          // the device UID: stable across reconnects
    let name: String
    let isMosaico: Bool
    /// Another app's virtual microphone (Camo, Jump Desktop, …): never picked automatically.
    let isVirtual: Bool
}

/// The virtual microphone MosaicoCam publishes (its Core Audio driver, AudioDriver/): apps record
/// "MosaicoCam Microphone"; MosaicoCam plays the filtered voice into its hidden twin, the feed.
enum VirtualMicConfig {
    static let micName = "MosaicoCam Microphone"
    static let micUID = "MosaicoCamMicrophone"
    static let feedUID = "MosaicoCamMicrophoneFeed"
    static let sampleRate = 48_000.0
}

/// Core Audio lookups for the microphone side.
enum AudioDevices {
    /// The board's USB microphone in webcam mode ("ESP-Mosaico Microphone", USB 303A:8102).
    static func isMosaico(name: String, modelUID: String) -> Bool {
        name.range(of: "ESP-Mosaico", options: .caseInsensitive) != nil
            || modelUID.range(of: "303A:8102", options: .caseInsensitive) != nil
    }

    static func inputDevices() -> [MicDevice] {
        allDeviceIDs().compactMap { id -> MicDevice? in
            guard channelCount(id, scope: kAudioObjectPropertyScopeInput) > 0,
                  let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
            // Our own microphone must never be the input: the voice would loop back on itself.
            if uid == VirtualMicConfig.micUID || uid == VirtualMicConfig.feedUID { return nil }
            if uint32(id, kAudioDevicePropertyIsHidden) == 1 { return nil }
            let name = string(id, kAudioObjectPropertyName) ?? uid
            let model = string(id, kAudioDevicePropertyModelUID) ?? ""
            let transport = uint32(id, kAudioDevicePropertyTransportType) ?? 0
            return MicDevice(id: uid, name: name, isMosaico: isMosaico(name: name, modelUID: model),
                             isVirtual: transport == kAudioDeviceTransportTypeVirtual || transport == kAudioDeviceTransportTypeAggregate)
        }
        .sorted { (rank($0), $0.name) < (rank($1), $1.name) }
    }

    private static func rank(_ device: MicDevice) -> Int { device.isMosaico ? 0 : (device.isVirtual ? 2 : 1) }

    /// The Core Audio object for a device UID (hidden devices included), or nil.
    static func deviceID(forUID uid: String) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var cfUID = uid as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { qualifier in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), qualifier, &size, &device)
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    static func nominalRate(_ id: AudioObjectID) -> Double {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &rate) == noErr ? rate : 0
    }

    /// True while some process does IO on the device (for our microphone: an app is recording it).
    static func isRunningSomewhere(_ id: AudioObjectID) -> Bool {
        uint32(id, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1
    }

    static func channelCount(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    // MARK: Change notifications

    /// Calls `handler` on the main queue whenever devices come or go.
    static func observeDeviceList(_ handler: @escaping @Sendable () -> Void) -> AudioObjectPropertyListenerBlock {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block)
        return block
    }

    /// Calls `handler` on the main queue when the device starts or stops running anywhere.
    static func observeRunning(_ id: AudioObjectID, _ handler: @escaping @Sendable () -> Void) -> AudioObjectPropertyListenerBlock {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        AudioObjectAddPropertyListenerBlock(id, &address, .main, block)
        return block
    }

    static func removeRunningObserver(_ id: AudioObjectID, _ block: @escaping AudioObjectPropertyListenerBlock) {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(id, &address, .main, block)
    }

    // MARK: Property helpers

    private static func allDeviceIDs() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }
}
