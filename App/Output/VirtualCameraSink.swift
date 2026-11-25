import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import os.log

private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "MosaicoCam", category: "sink")

/// Feeds processed frames into the camera extension's sink stream through CoreMediaIO.
/// The extension forwards them to every app that has the MosaicoCam camera open.
final class VirtualCameraSink: @unchecked Sendable {
    enum State: Equatable {
        case searching
        case connected
        case failed(String)
    }

    /// Called on the main queue when the state changes.
    var onStateChange: ((State) -> Void)?

    private let lock = NSLock()
    private var deviceID: CMIOObjectID = 0
    private var streamID: CMIOStreamID = 0
    private var queue: CMSimpleQueue?
    private var state: State = .searching
    private var retryTimer: DispatchSourceTimer?
    private let controlQueue = DispatchQueue(label: "mosaicocam.sink")
    private var sentFrames = 0
    private var droppedFrames = 0

    var isConnected: Bool { lock.withLock { queue != nil } }

    /// Starts looking for the virtual camera and connects once it appears.
    func start() {
        controlQueue.async { [weak self] in
            guard let self, self.retryTimer == nil else { return }
            // Without a listener, this process may keep the device list it saw at launch,
            // so a camera extension approved later would only show up after a relaunch.
            var address = CMIOObjectPropertyAddress(
                mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
            )
            CMIOObjectAddPropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &address, self.controlQueue) { [weak self] _, _ in
                log.notice("CoreMediaIO device list changed")
                self?.connectIfNeeded()
            }
            let timer = DispatchSource.makeTimerSource(queue: self.controlQueue)
            timer.schedule(deadline: .now(), repeating: 2.0)
            timer.setEventHandler { [weak self] in self?.connectIfNeeded() }
            timer.resume()
            self.retryTimer = timer
        }
    }

    /// Looks for the virtual camera right away (e.g. after the extension was approved).
    func refresh() {
        controlQueue.async { [weak self] in self?.connectIfNeeded() }
    }

    func stop() {
        controlQueue.async {
            self.retryTimer?.cancel()
            self.retryTimer = nil
            self.disconnect()
        }
    }

    /// Enqueues one NV12 frame. Drops it when the extension has not caught up.
    func send(_ pixelBuffer: CVPixelBuffer, time: CMTime) {
        lock.lock()
        guard let queue else {
            lock.unlock()
            return
        }
        if CMSimpleQueueGetCount(queue) >= CMSimpleQueueGetCapacity(queue) {
            droppedFrames += 1
            lock.unlock()
            return
        }
        lock.unlock()

        var formatDescription: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &formatDescription)
        guard let formatDescription else { return }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: VirtualCameraConfig.defaultFrameRate),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard let sampleBuffer else { return }
        lock.lock()
        defer { lock.unlock() }
        guard self.queue === queue else { return }
        let status = CMSimpleQueueEnqueue(queue, element: Unmanaged.passRetained(sampleBuffer).toOpaque())
        if status != noErr {
            Unmanaged.passUnretained(sampleBuffer).release()
            droppedFrames += 1
        } else {
            sentFrames += 1
        }
    }

    // MARK: - Connection

    private func connectIfNeeded() {
        if isConnected {
            // Detect the extension going away (deactivated or replaced).
            if findDevice() == nil {
                log.notice("Virtual camera disappeared")
                disconnect()
                setState(.searching)
            }
            return
        }
        guard let device = findDevice() else {
            if lock.withLock({ state }) != .searching {
                let devices: [CMIOObjectID] = getArray(CMIOObjectID(kCMIOObjectSystemObject), selector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices))
                log.notice("Virtual camera not found among \(devices.count) devices")
            }
            setState(.searching)
            return
        }
        log.notice("Found virtual camera device \(device)")
        guard let stream = findSinkStream(device: device) else {
            setState(.failed("The MosaicoCam camera has no sink stream"))
            return
        }
        var unmanagedQueue: Unmanaged<CMSimpleQueue>?
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var status = CMIOStreamCopyBufferQueue(stream, { _, _, _ in }, refcon, &unmanagedQueue)
        guard status == noErr, let bufferQueue = unmanagedQueue?.takeRetainedValue() else {
            setState(.failed("Could not open the virtual camera's buffer queue (\(status))"))
            return
        }
        status = CMIODeviceStartStream(device, stream)
        guard status == noErr else {
            setState(.failed("Could not start the virtual camera's sink stream (\(status))"))
            return
        }
        lock.withLock {
            deviceID = device
            streamID = stream
            queue = bufferQueue
        }
        log.notice("Connected to the virtual camera sink")
        setState(.connected)
    }

    private func disconnect() {
        lock.lock()
        let device = deviceID, stream = streamID, hadQueue = queue != nil
        queue = nil
        deviceID = 0
        streamID = 0
        lock.unlock()
        if hadQueue {
            CMIODeviceStopStream(device, stream)
            CMIOStreamCopyBufferQueue(stream, nil, nil, nil)
        }
    }

    private func setState(_ newState: State) {
        let changed: Bool = lock.withLock {
            guard state != newState else { return false }
            state = newState
            return true
        }
        if changed {
            DispatchQueue.main.async { self.onStateChange?(newState) }
        }
    }

    // MARK: - CoreMediaIO lookups

    private func findDevice() -> CMIOObjectID? {
        let devices: [CMIOObjectID] = getArray(
            CMIOObjectID(kCMIOObjectSystemObject),
            selector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices)
        )
        let wanted = VirtualCameraConfig.deviceID.uuidString
        for device in devices {
            if let uid = getString(device, selector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID)), uid == wanted {
                return device
            }
        }
        // Fall back to the name, in case the UID format differs.
        for device in devices {
            if getString(device, selector: CMIOObjectPropertySelector(kCMIOObjectPropertyName)) == VirtualCameraConfig.deviceName {
                return device
            }
        }
        return nil
    }

    private func findSinkStream(device: CMIOObjectID) -> CMIOStreamID? {
        let streams: [CMIOStreamID] = getArray(device, selector: CMIOObjectPropertySelector(kCMIODevicePropertyStreams))
        for stream in streams {
            // The extension names its streams "<device>.Video" and "<device>.Sink".
            if let name = getString(stream, selector: CMIOObjectPropertySelector(kCMIOObjectPropertyName)), name.hasSuffix(".Sink") {
                return stream
            }
        }
        // The extension adds the sink after the source stream.
        return streams.count > 1 ? streams[1] : nil
    }

    private func getArray<T: FixedWidthInteger>(_ object: CMIOObjectID, selector: CMIOObjectPropertySelector) -> [T] {
        var address = CMIOObjectPropertyAddress(
            mSelector: selector,
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var values = [T](repeating: 0, count: Int(size) / MemoryLayout<T>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(object, &address, 0, nil, size, &used, &values) == noErr else { return [] }
        return Array(values.prefix(Int(used) / MemoryLayout<T>.size))
    }

    private func getString(_ object: CMIOObjectID, selector: CMIOObjectPropertySelector) -> String? {
        var address = CMIOObjectPropertyAddress(
            mSelector: selector,
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var value: Unmanaged<CFString>?
        var used: UInt32 = 0
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            CMIOObjectGetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<CFString?>.size), &used, pointer)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
