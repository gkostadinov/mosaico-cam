// MosaicoCamMicrophone.c
// SPDX-License-Identifier: MIT
//
// MosaicoCam Microphone: a Core Audio server plug-in (HAL plug-in) written in plain C against
// <CoreAudio/AudioServerPlugIn.h>. It publishes two devices that share one clock and one
// in-process loopback ring:
//
//   "MosaicoCam Microphone"       UID MosaicoCamMicrophone       visible input device
//   "MosaicoCam Microphone Feed"  UID MosaicoCamMicrophoneFeed   hidden output device
//
// The MosaicoCam app plays its filtered microphone signal into the feed device (found by UID,
// since hidden devices are not in the system device list). Every app that records from the
// microphone device receives that signal. Both devices run at 48 kHz, mono, 32-bit float.
//
// How the loopback works
// ----------------------
// Both devices derive their zero time stamps from the same host-time anchor and period, so a
// sample time means the same instant on both devices. WriteMix on the feed device stores each
// frame in a ring slot together with the sample time it was written for. ReadInput on the
// microphone returns the frame stored for exactly the requested sample time, or 0.0 when the
// slot holds another sample time. Reads never consume anything, so every client gets the same
// signal, and a microphone with nothing feeding it is silent instead of repeating stale audio.
//
// The ring is lock-free: one writer (the feed device's IO thread) and any number of readers.
// Each slot works like a tiny sequence lock: the writer invalidates the slot's sample time,
// stores the sample, then publishes the new sample time; a reader accepts a sample only if it
// saw the requested sample time both before and after loading it.
//
// The real-time entry points (GetZeroTimeStamp, Begin/Do/EndIOOperation) never allocate,
// lock or call into Core Foundation.

#include <CoreAudio/AudioServerPlugIn.h>
#include <mach/mach_time.h>
#include <os/log.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#pragma mark - Public constants

// The MosaicoCam app depends on these values. Keep them in sync with the app.
#define kManufacturerName       "MosaicoCam"
#define kMicDeviceName          "MosaicoCam Microphone"
#define kMicDeviceUID           "MosaicoCamMicrophone"
#define kMicModelUID            "MosaicoCamMicrophoneModel"
#define kFeedDeviceName         "MosaicoCam Microphone Feed"
#define kFeedDeviceUID          "MosaicoCamMicrophoneFeed"
#define kFeedModelUID           "MosaicoCamMicrophoneFeedModel"

#define kSampleRate             48000.0
#define kChannelCount           1u
#define kBytesPerSample         ((UInt32)sizeof(Float32))
#define kBytesPerFrame          (kChannelCount * kBytesPerSample)

// Frames between two zero time stamps. The HAL requires at least 10923.
#define kZeroTimeStampPeriod    16384u

// Loopback ring size in frames. Must be a power of two and comfortably larger than the
// largest IO buffer either device can use, so a slot survives until the microphone reads it.
#define kRingFrames             32768u
#define kRingMask               (kRingFrames - 1u)

// Both devices report this clock domain: they run from the same clock.
#define kClockDomain            0x4D43414Du // "MCAM"

// The loopback adds no latency of its own beyond the IO buffers the HAL chooses.
#define kDeviceLatencyFrames    0u
#define kSafetyOffsetFrames     0u
#define kStreamLatencyFrames    0u

#pragma mark - Object IDs

enum {
    kObjectID_PlugIn     = kAudioObjectPlugInObject,
    kObjectID_MicDevice  = 2,
    kObjectID_MicStream  = 3,
    kObjectID_FeedDevice = 4,
    kObjectID_FeedStream = 5,
};

typedef struct {
    AudioObjectID deviceID;
    AudioObjectID streamID;
    bool          isInput;      // true: one input stream; false: one output stream
    CFStringRef   name;
    CFStringRef   uid;
    CFStringRef   modelUID;
    UInt32        terminalType;
    UInt32        isHidden;
    UInt32        canBeDefault;
} DeviceInfo;

static const DeviceInfo kMicDevice = {
    .deviceID     = kObjectID_MicDevice,
    .streamID     = kObjectID_MicStream,
    .isInput      = true,
    .name         = CFSTR(kMicDeviceName),
    .uid          = CFSTR(kMicDeviceUID),
    .modelUID     = CFSTR(kMicModelUID),
    .terminalType = kAudioStreamTerminalTypeMicrophone,
    .isHidden     = 0,
    .canBeDefault = 1,
};

static const DeviceInfo kFeedDevice = {
    .deviceID     = kObjectID_FeedDevice,
    .streamID     = kObjectID_FeedStream,
    .isInput      = false,
    .name         = CFSTR(kFeedDeviceName),
    .uid          = CFSTR(kFeedDeviceUID),
    .modelUID     = CFSTR(kFeedModelUID),
    .terminalType = kAudioStreamTerminalTypeLine,
    .isHidden     = 1,
    .canBeDefault = 0,
};

#pragma mark - State

typedef struct {
    _Atomic(UInt32) ioClientCount;  // StartIO minus StopIO calls
    _Atomic(UInt32) streamIsActive; // kAudioStreamPropertyIsActive of the device's stream
} DeviceState;

static DeviceState gMicState;
static DeviceState gFeedState;

// Guards the StartIO/StopIO bookkeeping. Never taken on the IO path.
static pthread_mutex_t gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static UInt32 gTotalIOClients = 0; // across both devices, guarded by gStateMutex

static AudioServerPlugInHostRef gHost = NULL;
static _Atomic(UInt32) gRefCount = 1;
static pthread_once_t gSetUpOnce = PTHREAD_ONCE_INIT;

// Shared clock: host ticks per frame and the host time of sample time 0. The anchor is set
// when IO starts while neither device was running.
static Float64 gHostTicksPerFrame = 0.0;
static _Atomic(UInt64) gAnchorHostTime = 0;

// Loopback ring. kInvalidSampleTime marks a slot that holds nothing usable. Sample times can
// be negative right after IO starts (input times lag the anchor), so the marker is INT64_MIN.
#define kInvalidSampleTime INT64_MIN
static _Atomic(SInt64)  gRingSampleTimes[kRingFrames];
static _Atomic(Float32) gRingSamples[kRingFrames];

#pragma mark - Driver interface declarations

static HRESULT  Driver_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface);
static ULONG    Driver_AddRef(void *inDriver);
static ULONG    Driver_Release(void *inDriver);
static OSStatus Driver_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus Driver_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription,
                                    const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID);
static OSStatus Driver_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus Driver_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                       const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus Driver_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                          const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus Driver_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                        UInt64 inChangeAction, void *inChangeInfo);
static OSStatus Driver_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                      UInt64 inChangeAction, void *inChangeInfo);
static Boolean  Driver_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                                   const AudioObjectPropertyAddress *inAddress);
static OSStatus Driver_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                                          const AudioObjectPropertyAddress *inAddress, Boolean *outIsSettable);
static OSStatus Driver_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                                           const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize,
                                           const void *inQualifierData, UInt32 *outDataSize);
static OSStatus Driver_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                                       const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize,
                                       const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData);
static OSStatus Driver_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                                       const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize,
                                       const void *inQualifierData, UInt32 inDataSize, const void *inData);
static OSStatus Driver_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus Driver_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus Driver_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                        Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed) CA_REALTIME_API;
static OSStatus Driver_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                         UInt32 inOperationID, Boolean *outWillDo, Boolean *outWillDoInPlace);
static OSStatus Driver_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                        UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                        const AudioServerPlugInIOCycleInfo *inIOCycleInfo) CA_REALTIME_API;
static OSStatus Driver_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID,
                                     UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                     const AudioServerPlugInIOCycleInfo *inIOCycleInfo, void *ioMainBuffer,
                                     void *ioSecondaryBuffer) CA_REALTIME_API;
static OSStatus Driver_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                      UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                      const AudioServerPlugInIOCycleInfo *inIOCycleInfo) CA_REALTIME_API;

static AudioServerPlugInDriverInterface gDriverInterface = {
    ._reserved                        = NULL,
    .QueryInterface                   = Driver_QueryInterface,
    .AddRef                           = Driver_AddRef,
    .Release                          = Driver_Release,
    .Initialize                       = Driver_Initialize,
    .CreateDevice                     = Driver_CreateDevice,
    .DestroyDevice                    = Driver_DestroyDevice,
    .AddDeviceClient                  = Driver_AddDeviceClient,
    .RemoveDeviceClient               = Driver_RemoveDeviceClient,
    .PerformDeviceConfigurationChange = Driver_PerformDeviceConfigurationChange,
    .AbortDeviceConfigurationChange   = Driver_AbortDeviceConfigurationChange,
    .HasProperty                      = Driver_HasProperty,
    .IsPropertySettable               = Driver_IsPropertySettable,
    .GetPropertyDataSize              = Driver_GetPropertyDataSize,
    .GetPropertyData                  = Driver_GetPropertyData,
    .SetPropertyData                  = Driver_SetPropertyData,
    .StartIO                          = Driver_StartIO,
    .StopIO                           = Driver_StopIO,
    .GetZeroTimeStamp                 = Driver_GetZeroTimeStamp,
    .WillDoIOOperation                = Driver_WillDoIOOperation,
    .BeginIOOperation                 = Driver_BeginIOOperation,
    .DoIOOperation                    = Driver_DoIOOperation,
    .EndIOOperation                   = Driver_EndIOOperation,
};
static AudioServerPlugInDriverInterface *gDriverInterfacePtr = &gDriverInterface;
static AudioServerPlugInDriverRef const gDriverRef = &gDriverInterfacePtr;

#pragma mark - Helpers

// Failures other than "no such property" go to the log (subsystem ...mosaicocam.audio-driver):
// the HAL hides its own reasons for dropping a device, so this is the way to see them.
static os_log_t gLog;

static void FourCC(UInt32 inValue, char outText[5]) {
    for (int i = 0; i < 4; i++) {
        const char c = (char)((inValue >> (24 - 8 * i)) & 0xFFu);
        outText[i] = (c >= 32 && c < 127) ? c : '?';
    }
    outText[4] = 0;
}

// Every property call, with its answer (os_log default level: `log show --predicate
// 'subsystem == "MosaicoCamMicrophone"'`). Cheap: the HAL asks about properties rarely.
static void Trace(const char *inCall, const void *inDriver, AudioObjectID inObjectID, const AudioObjectPropertyAddress *inAddress,
                  UInt32 inQualifierSize, UInt32 inDataSize, OSStatus inStatus, UInt32 inResultSize);

static void LogFailure(const char *inCall, AudioObjectID inObjectID, const AudioObjectPropertyAddress *inAddress, OSStatus inStatus) {
    if (inStatus == kAudioHardwareNoError || inStatus == kAudioHardwareUnknownPropertyError || gLog == NULL || inAddress == NULL) {
        return;
    }
    char selector[5], scope[5], status[5];
    FourCC(inAddress->mSelector, selector);
    FourCC(inAddress->mScope, scope);
    FourCC((UInt32)inStatus, status);
    os_log_error(gLog, "%{public}s object %u '%{public}s' scope '%{public}s' element %u failed: '%{public}s' (%d)", inCall,
                 inObjectID, selector, scope, inAddress->mElement, status, (int)inStatus);
}


static void Trace(const char *inCall, const void *inDriver, AudioObjectID inObjectID, const AudioObjectPropertyAddress *inAddress,
                  UInt32 inQualifierSize, UInt32 inDataSize, OSStatus inStatus, UInt32 inResultSize) {
    if (gLog == NULL) {
        return;
    }
    char selector[5] = "----", scope[5] = "----", status[5];
    if (inAddress != NULL) {
        FourCC(inAddress->mSelector, selector);
        FourCC(inAddress->mScope, scope);
    }
    FourCC((UInt32)inStatus, status);
    os_log_debug(gLog, "%{public}s%{public}s obj %u '%{public}s' '%{public}s' q%u in%u -> '%{public}s' %d size %u", inCall,
           inDriver == (const void *)gDriverRef ? "" : " (OTHER DRIVER REF)", inObjectID, selector, scope, inQualifierSize,
           inDataSize, inStatus == 0 ? "ok" : status, (int)inStatus, inResultSize);
}

static const DeviceInfo *DeviceForID(AudioObjectID inObjectID) CA_REALTIME_API {
    switch (inObjectID) {
        case kObjectID_MicDevice:  return &kMicDevice;
        case kObjectID_FeedDevice: return &kFeedDevice;
        default:                   return NULL;
    }
}

static const DeviceInfo *DeviceForStreamID(AudioObjectID inObjectID) {
    switch (inObjectID) {
        case kObjectID_MicStream:  return &kMicDevice;
        case kObjectID_FeedStream: return &kFeedDevice;
        default:                   return NULL;
    }
}

static DeviceState *StateForDevice(const DeviceInfo *inDevice) CA_REALTIME_API {
    return inDevice->isInput ? &gMicState : &gFeedState;
}

static UInt64 HostTimeNow(void) CA_REALTIME_API {
    // mach_absolute_time() only reads the timebase and is real-time safe, but it carries no
    // 'nonblocking' annotation, so clang's function-effect analysis cannot know that.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wfunction-effects"
    return mach_absolute_time();
#pragma clang diagnostic pop
}

static AudioStreamBasicDescription StreamFormat(void) {
    AudioStreamBasicDescription format = {
        .mSampleRate       = kSampleRate,
        .mFormatID         = kAudioFormatLinearPCM,
        .mFormatFlags      = kAudioFormatFlagsNativeFloatPacked,
        .mBytesPerPacket   = kBytesPerFrame,
        .mFramesPerPacket  = 1,
        .mBytesPerFrame    = kBytesPerFrame,
        .mChannelsPerFrame = kChannelCount,
        .mBitsPerChannel   = 8u * kBytesPerSample,
        .mReserved         = 0,
    };
    return format;
}

static bool FormatIsSupported(const AudioStreamBasicDescription *inFormat) {
    // Mono needs no interleaving decision, so kAudioFormatFlagIsNonInterleaved is accepted too.
    return inFormat->mSampleRate == kSampleRate
        && inFormat->mFormatID == kAudioFormatLinearPCM
        && (inFormat->mFormatFlags & kAudioFormatFlagIsFloat) != 0
        && (inFormat->mFormatFlags & kAudioFormatFlagIsBigEndian) == ((UInt32)kAudioFormatFlagsNativeEndian & (UInt32)kAudioFormatFlagIsBigEndian)
        && inFormat->mFramesPerPacket == 1
        && inFormat->mBytesPerFrame == kBytesPerFrame
        && inFormat->mBytesPerPacket == kBytesPerFrame
        && inFormat->mChannelsPerFrame == kChannelCount
        && inFormat->mBitsPerChannel == 8u * kBytesPerSample;
}

// True for scopes in which a device with the given direction has data: global, wildcard,
// and its own direction.
static bool ScopeIncludesDirection(AudioObjectPropertyScope inScope, bool inIsInput) {
    return inScope == kAudioObjectPropertyScopeGlobal
        || inScope == kAudioObjectPropertyScopeWildcard
        || inScope == (inIsInput ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput);
}

// True when the optional qualifier of kAudioObjectPropertyOwnedObjects (an array of class IDs)
// admits an object of the given class.
static bool QualifierAdmitsClass(UInt32 inQualifierDataSize, const void *inQualifierData, AudioClassID inClassID) {
    if (inQualifierData == NULL || inQualifierDataSize < sizeof(AudioClassID)) {
        return true;
    }
    const AudioClassID *classes = (const AudioClassID *)inQualifierData;
    const UInt32 count = inQualifierDataSize / (UInt32)sizeof(AudioClassID);
    for (UInt32 i = 0; i < count; i++) {
        if (classes[i] == inClassID || classes[i] == kAudioObjectClassID) {
            return true;
        }
    }
    return false;
}

#pragma mark - Property output

// One code path computes both the size and the data of a property: with data == NULL only
// the size is reported (GetPropertyDataSize and HasProperty), otherwise the data is written.
typedef struct {
    void  *data;     // NULL when only the size is wanted
    UInt32 capacity; // bytes available at data
    UInt32 size;     // bytes the property needs (size query) or wrote (data query)
} PropertyOut;

static OSStatus Put(PropertyOut *ioOut, const void *inBytes, UInt32 inSize) {
    if (ioOut->data != NULL) {
        if (ioOut->capacity < inSize) {
            return kAudioHardwareBadPropertySizeError;
        }
        memcpy(ioOut->data, inBytes, inSize);
    }
    ioOut->size = inSize;
    return kAudioHardwareNoError;
}

// Lists write as many whole items as fit, which is how the HAL expects arrays to behave.
static OSStatus PutArray(PropertyOut *ioOut, const void *inItems, UInt32 inItemSize, UInt32 inCount) {
    UInt32 count = inCount;
    if (ioOut->data != NULL) {
        const UInt32 fit = ioOut->capacity / inItemSize;
        if (count > fit) {
            count = fit;
        }
        if (count > 0) {
            memcpy(ioOut->data, inItems, (size_t)count * inItemSize);
        }
    }
    ioOut->size = count * inItemSize;
    return kAudioHardwareNoError;
}

static OSStatus PutUInt32(PropertyOut *ioOut, UInt32 inValue) {
    return Put(ioOut, &inValue, (UInt32)sizeof(inValue));
}

static OSStatus PutFloat64(PropertyOut *ioOut, Float64 inValue) {
    return Put(ioOut, &inValue, (UInt32)sizeof(inValue));
}

static OSStatus PutObjectIDs(PropertyOut *ioOut, const AudioObjectID *inIDs, UInt32 inCount) {
    return PutArray(ioOut, inIDs, (UInt32)sizeof(AudioObjectID), inCount);
}

// The caller releases returned CF objects. The strings here are compile-time constants, for
// which retain and release do nothing, but the retain keeps the ownership rule explicit.
static OSStatus PutCFString(PropertyOut *ioOut, CFStringRef inString) {
    const OSStatus status = Put(ioOut, &inString, (UInt32)sizeof(inString));
    if (status == kAudioHardwareNoError && ioOut->data != NULL) {
        CFRetain(inString);
    }
    return status;
}

// Looks a CFString qualifier (a UID) up among the devices. kAudioObjectUnknown if no match.
static OSStatus TranslateUID(UInt32 inQualifierDataSize, const void *inQualifierData, bool inMatchDevices,
                             PropertyOut *ioOut) {
    AudioObjectID result = kAudioObjectUnknown;
    if (ioOut->data != NULL) {
        if (inQualifierData == NULL || inQualifierDataSize != sizeof(CFStringRef)) {
            return kAudioHardwareBadPropertySizeError;
        }
        const CFStringRef uid = *(const CFStringRef *)inQualifierData;
        if (inMatchDevices && uid != NULL && CFGetTypeID(uid) == CFStringGetTypeID()) {
            if (CFEqual(uid, kMicDevice.uid)) {
                result = kMicDevice.deviceID;
            } else if (CFEqual(uid, kFeedDevice.uid)) {
                result = kFeedDevice.deviceID;
            }
        }
    }
    return PutUInt32(ioOut, result);
}

#pragma mark - Plug-in object properties

static OSStatus PlugIn_GetProperty(const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize,
                                   const void *inQualifierData, PropertyOut *ioOut) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return PutUInt32(ioOut, kAudioObjectClassID);
        case kAudioObjectPropertyClass:
            return PutUInt32(ioOut, kAudioPlugInClassID);
        case kAudioObjectPropertyOwner:
            return PutUInt32(ioOut, kAudioObjectUnknown);
        case kAudioObjectPropertyManufacturer:
            return PutCFString(ioOut, CFSTR(kManufacturerName));
        case kAudioObjectPropertyOwnedObjects: {
            AudioObjectID ids[2] = { kAudioObjectUnknown, kAudioObjectUnknown };
            UInt32 count = 0;
            if (QualifierAdmitsClass(inQualifierDataSize, inQualifierData, kAudioDeviceClassID)) {
                ids[count++] = kObjectID_MicDevice;
                ids[count++] = kObjectID_FeedDevice;
            }
            return PutObjectIDs(ioOut, ids, count);
        }
        case kAudioPlugInPropertyDeviceList: {
            const AudioObjectID ids[2] = { kObjectID_MicDevice, kObjectID_FeedDevice };
            return PutObjectIDs(ioOut, ids, 2);
        }
        case kAudioPlugInPropertyTranslateUIDToDevice:
            return TranslateUID(inQualifierDataSize, inQualifierData, true, ioOut);
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyClockDeviceList:
            return PutObjectIDs(ioOut, NULL, 0);
        case kAudioPlugInPropertyTranslateUIDToBox:
        case kAudioPlugInPropertyTranslateUIDToClockDevice:
            return TranslateUID(inQualifierDataSize, inQualifierData, false, ioOut);
        case kAudioPlugInPropertyResourceBundle:
            // Relative to the plug-in bundle; empty means the plug-in bundle itself.
            return PutCFString(ioOut, CFSTR(""));
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

#pragma mark - Device object properties

static OSStatus Device_GetProperty(const DeviceInfo *inDevice, const AudioObjectPropertyAddress *inAddress,
                                   UInt32 inQualifierDataSize, const void *inQualifierData, PropertyOut *ioOut) {
    const AudioObjectPropertyScope scope = inAddress->mScope;
    const bool inOwnScope = ScopeIncludesDirection(scope, inDevice->isInput);
    const AudioObjectPropertyScope directionScope =
        inDevice->isInput ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;

    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return PutUInt32(ioOut, kAudioObjectClassID);
        case kAudioObjectPropertyClass:
            return PutUInt32(ioOut, kAudioDeviceClassID);
        case kAudioObjectPropertyOwner:
            return PutUInt32(ioOut, kObjectID_PlugIn);
        case kAudioObjectPropertyName:
            return PutCFString(ioOut, inDevice->name);
        case kAudioObjectPropertyManufacturer:
            return PutCFString(ioOut, CFSTR(kManufacturerName));
        case kAudioObjectPropertyOwnedObjects: {
            // The device owns its stream only; there are no controls.
            const bool include = inOwnScope
                && QualifierAdmitsClass(inQualifierDataSize, inQualifierData, kAudioStreamClassID);
            return PutObjectIDs(ioOut, &inDevice->streamID, include ? 1u : 0u);
        }
        case kAudioDevicePropertyStreams:
            return PutObjectIDs(ioOut, &inDevice->streamID, inOwnScope ? 1u : 0u);
        case kAudioObjectPropertyControlList:
            return PutObjectIDs(ioOut, NULL, 0);
        case kAudioDevicePropertyDeviceUID:
            return PutCFString(ioOut, inDevice->uid);
        case kAudioDevicePropertyModelUID:
            return PutCFString(ioOut, inDevice->modelUID);
        case kAudioDevicePropertyTransportType:
            return PutUInt32(ioOut, kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices:
            return PutObjectIDs(ioOut, &inDevice->deviceID, 1);
        case kAudioDevicePropertyClockDomain:
            return PutUInt32(ioOut, kClockDomain);
        case kAudioDevicePropertyDeviceIsAlive:
            return PutUInt32(ioOut, 1);
        case kAudioDevicePropertyDeviceIsRunning: {
            const UInt32 clients = atomic_load_explicit(&StateForDevice(inDevice)->ioClientCount, memory_order_relaxed);
            return PutUInt32(ioOut, clients > 0 ? 1u : 0u);
        }
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            // Valid in every scope; only the device's own direction can be the default.
            return PutUInt32(ioOut, (inDevice->canBeDefault != 0 && inOwnScope) ? 1u : 0u);
        // The HAL asks for both of these in BOTH directions while it builds a device, even a
        // one-way one, and drops the device on the first "no such property". The direction a
        // device doesn't have answers 0.
        case kAudioDevicePropertyLatency:
            return PutUInt32(ioOut, inOwnScope ? kDeviceLatencyFrames : 0u);
        case kAudioDevicePropertySafetyOffset:
            return PutUInt32(ioOut, inOwnScope ? kSafetyOffsetFrames : 0u);
        case kAudioDevicePropertyNominalSampleRate:
            return PutFloat64(ioOut, kSampleRate);
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            const AudioValueRange range = { kSampleRate, kSampleRate };
            return PutArray(ioOut, &range, (UInt32)sizeof(range), 1);
        }
        case kAudioDevicePropertyIsHidden:
            return PutUInt32(ioOut, inDevice->isHidden);
        case kAudioDevicePropertyZeroTimeStampPeriod:
            return PutUInt32(ioOut, kZeroTimeStampPeriod);
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            // Mono device: both sides of a stereo pair are channel 1.
            if (scope != directionScope) {
                return kAudioHardwareUnknownPropertyError;
            }
            const UInt32 channels[2] = { 1, 1 };
            return Put(ioOut, channels, (UInt32)sizeof(channels));
        }
        case kAudioDevicePropertyPreferredChannelLayout: {
            if (scope != directionScope) {
                return kAudioHardwareUnknownPropertyError;
            }
            // AudioChannelLayout already holds one AudioChannelDescription, which is exactly
            // what a one-channel layout needs.
            AudioChannelLayout layout;
            memset(&layout, 0, sizeof(layout));
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
            layout.mNumberChannelDescriptions = kChannelCount;
            layout.mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Mono;
            return Put(ioOut, &layout, (UInt32)sizeof(layout));
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static bool Device_IsPropertySettable(const AudioObjectPropertyAddress *inAddress) {
    return inAddress->mSelector == kAudioDevicePropertyNominalSampleRate;
}

static OSStatus Device_SetProperty(const DeviceInfo *inDevice, const AudioObjectPropertyAddress *inAddress,
                                   UInt32 inDataSize, const void *inData) {
    (void)inDevice;
    switch (inAddress->mSelector) {
        case kAudioDevicePropertyNominalSampleRate: {
            if (inDataSize != sizeof(Float64)) {
                return kAudioHardwareBadPropertySizeError;
            }
            Float64 rate;
            memcpy(&rate, inData, sizeof(rate));
            // 48 kHz is the only rate, so setting it is a no-op and anything else is refused.
            return rate == kSampleRate ? kAudioHardwareNoError : kAudioDeviceUnsupportedFormatError;
        }
        default:
            return kAudioHardwareUnsupportedOperationError;
    }
}

#pragma mark - Stream object properties

static OSStatus Stream_GetProperty(const DeviceInfo *inDevice, const AudioObjectPropertyAddress *inAddress,
                                   PropertyOut *ioOut) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return PutUInt32(ioOut, kAudioObjectClassID);
        case kAudioObjectPropertyClass:
            return PutUInt32(ioOut, kAudioStreamClassID);
        case kAudioObjectPropertyOwner:
            return PutUInt32(ioOut, inDevice->deviceID);
        case kAudioObjectPropertyOwnedObjects:
            return PutObjectIDs(ioOut, NULL, 0);
        case kAudioStreamPropertyIsActive:
            return PutUInt32(ioOut, atomic_load_explicit(&StateForDevice(inDevice)->streamIsActive, memory_order_relaxed));
        case kAudioStreamPropertyDirection:
            // 1 = input, 0 = output.
            return PutUInt32(ioOut, inDevice->isInput ? 1u : 0u);
        case kAudioStreamPropertyTerminalType:
            return PutUInt32(ioOut, inDevice->terminalType);
        case kAudioStreamPropertyStartingChannel:
            return PutUInt32(ioOut, 1);
        case kAudioStreamPropertyLatency:
            return PutUInt32(ioOut, kStreamLatencyFrames);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: {
            const AudioStreamBasicDescription format = StreamFormat();
            return Put(ioOut, &format, (UInt32)sizeof(format));
        }
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            const AudioStreamRangedDescription formats[1] = {
                { .mFormat = StreamFormat(), .mSampleRateRange = { kSampleRate, kSampleRate } },
            };
            return PutArray(ioOut, formats, (UInt32)sizeof(formats[0]), 1);
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static bool Stream_IsPropertySettable(const AudioObjectPropertyAddress *inAddress) {
    switch (inAddress->mSelector) {
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            return true;
        default:
            return false;
    }
}

static OSStatus Stream_SetProperty(const DeviceInfo *inDevice, const AudioObjectPropertyAddress *inAddress,
                                   UInt32 inDataSize, const void *inData) {
    switch (inAddress->mSelector) {
        case kAudioStreamPropertyIsActive: {
            if (inDataSize != sizeof(UInt32)) {
                return kAudioHardwareBadPropertySizeError;
            }
            UInt32 value;
            memcpy(&value, inData, sizeof(value));
            const UInt32 isActive = value != 0 ? 1u : 0u;
            const UInt32 previous = atomic_exchange_explicit(&StateForDevice(inDevice)->streamIsActive, isActive,
                                                             memory_order_relaxed);
            if (previous != isActive && gHost != NULL) {
                const AudioObjectPropertyAddress changed = {
                    kAudioStreamPropertyIsActive, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
                };
                gHost->PropertiesChanged(gHost, inDevice->streamID, 1, &changed);
            }
            return kAudioHardwareNoError;
        }
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: {
            if (inDataSize != sizeof(AudioStreamBasicDescription)) {
                return kAudioHardwareBadPropertySizeError;
            }
            AudioStreamBasicDescription format;
            memcpy(&format, inData, sizeof(format));
            // There is one format, so a valid request changes nothing.
            return FormatIsSupported(&format) ? kAudioHardwareNoError : kAudioDeviceUnsupportedFormatError;
        }
        default:
            return kAudioHardwareUnsupportedOperationError;
    }
}

#pragma mark - Property dispatch

typedef enum { kObjectKindNone, kObjectKindPlugIn, kObjectKindDevice, kObjectKindStream } ObjectKind;

static ObjectKind KindOfObject(AudioObjectID inObjectID, const DeviceInfo **outDevice) {
    *outDevice = NULL;
    if (inObjectID == kObjectID_PlugIn) {
        return kObjectKindPlugIn;
    }
    if ((*outDevice = DeviceForID(inObjectID)) != NULL) {
        return kObjectKindDevice;
    }
    if ((*outDevice = DeviceForStreamID(inObjectID)) != NULL) {
        return kObjectKindStream;
    }
    return kObjectKindNone;
}

static OSStatus Object_GetProperty(AudioObjectID inObjectID, const AudioObjectPropertyAddress *inAddress,
                                   UInt32 inQualifierDataSize, const void *inQualifierData, PropertyOut *ioOut) {
    if (inAddress == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    const DeviceInfo *device;
    switch (KindOfObject(inObjectID, &device)) {
        case kObjectKindPlugIn:
            return PlugIn_GetProperty(inAddress, inQualifierDataSize, inQualifierData, ioOut);
        case kObjectKindDevice:
            return Device_GetProperty(device, inAddress, inQualifierDataSize, inQualifierData, ioOut);
        case kObjectKindStream:
            return Stream_GetProperty(device, inAddress, ioOut);
        case kObjectKindNone:
            return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareBadObjectError;
}

static Boolean Driver_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                                  const AudioObjectPropertyAddress *inAddress) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef) {
        Trace("HasProperty", inDriver, inObjectID, inAddress, 0, 0, kAudioHardwareBadObjectError, 0);
        return false;
    }
    PropertyOut sizeOnly = { NULL, 0, 0 };
    const OSStatus status = Object_GetProperty(inObjectID, inAddress, 0, NULL, &sizeOnly);
    Trace("HasProperty", inDriver, inObjectID, inAddress, 0, 0, status, sizeOnly.size);
    return status == kAudioHardwareNoError;
}

static OSStatus Driver_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                                          const AudioObjectPropertyAddress *inAddress, Boolean *outIsSettable) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef) {
        Trace("IsPropertySettable", inDriver, inObjectID, inAddress, 0, 0, kAudioHardwareBadObjectError, 0);
        return kAudioHardwareBadObjectError;
    }
    if (outIsSettable == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    PropertyOut sizeOnly = { NULL, 0, 0 };
    const OSStatus status = Object_GetProperty(inObjectID, inAddress, 0, NULL, &sizeOnly);
    if (status != kAudioHardwareNoError) {
        return status;
    }
    const DeviceInfo *device;
    switch (KindOfObject(inObjectID, &device)) {
        case kObjectKindDevice: *outIsSettable = Device_IsPropertySettable(inAddress); break;
        case kObjectKindStream: *outIsSettable = Stream_IsPropertySettable(inAddress); break;
        case kObjectKindPlugIn:
        case kObjectKindNone:   *outIsSettable = false; break;
    }
    return kAudioHardwareNoError;
}

static OSStatus Driver_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                                           const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize,
                                           const void *inQualifierData, UInt32 *outDataSize) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef) {
        Trace("GetPropertyDataSize", inDriver, inObjectID, inAddress, inQualifierDataSize, 0, kAudioHardwareBadObjectError, 0);
        return kAudioHardwareBadObjectError;
    }
    if (outDataSize == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    PropertyOut sizeOnly = { NULL, 0, 0 };
    const OSStatus status = Object_GetProperty(inObjectID, inAddress, inQualifierDataSize, inQualifierData, &sizeOnly);
    if (status == kAudioHardwareNoError) {
        *outDataSize = sizeOnly.size;
    }
    Trace("GetPropertyDataSize", inDriver, inObjectID, inAddress, inQualifierDataSize, 0, status, sizeOnly.size);
    LogFailure("GetPropertyDataSize", inObjectID, inAddress, status);
    return status;
}

static OSStatus Driver_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                                       const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize,
                                       const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef) {
        Trace("GetPropertyData", inDriver, inObjectID, inAddress, inQualifierDataSize, inDataSize, kAudioHardwareBadObjectError, 0);
        return kAudioHardwareBadObjectError;
    }
    if (outDataSize == NULL) {
        Trace("GetPropertyData", inDriver, inObjectID, inAddress, inQualifierDataSize, inDataSize, kAudioHardwareIllegalOperationError, 0);
        return kAudioHardwareIllegalOperationError;
    }
    // An empty property (a device's control list, an empty box list, the streams of the other
    // direction) comes with no buffer at all: the HAL passes NULL for a zero-byte read. Refusing
    // that made the HAL drop both devices.
    if (outData == NULL) {
        PropertyOut sizeOnly = { NULL, 0, 0 };
        OSStatus status = Object_GetProperty(inObjectID, inAddress, inQualifierDataSize, inQualifierData, &sizeOnly);
        if (status == kAudioHardwareNoError && sizeOnly.size != 0) {
            status = kAudioHardwareBadPropertySizeError;
        }
        if (status == kAudioHardwareNoError) {
            *outDataSize = 0;
        }
        Trace("GetPropertyData", inDriver, inObjectID, inAddress, inQualifierDataSize, inDataSize, status, 0);
        LogFailure("GetPropertyData", inObjectID, inAddress, status);
        return status;
    }
    PropertyOut out = { outData, inDataSize, 0 };
    const OSStatus status = Object_GetProperty(inObjectID, inAddress, inQualifierDataSize, inQualifierData, &out);
    if (status == kAudioHardwareNoError) {
        *outDataSize = out.size;
    }
    Trace("GetPropertyData", inDriver, inObjectID, inAddress, inQualifierDataSize, inDataSize, status, out.size);
    LogFailure("GetPropertyData", inObjectID, inAddress, status);
    return status;
}

static OSStatus Driver_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID,
                                       const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize,
                                       const void *inQualifierData, UInt32 inDataSize, const void *inData) {
    (void)inClientProcessID;
    (void)inQualifierDataSize;
    (void)inQualifierData;
    if (inDriver != gDriverRef) {
        return kAudioHardwareBadObjectError;
    }
    PropertyOut sizeOnly = { NULL, 0, 0 };
    const OSStatus status = Object_GetProperty(inObjectID, inAddress, 0, NULL, &sizeOnly);
    if (status != kAudioHardwareNoError) {
        return status;
    }
    if (inData == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    const DeviceInfo *device;
    switch (KindOfObject(inObjectID, &device)) {
        case kObjectKindDevice: return Device_SetProperty(device, inAddress, inDataSize, inData);
        case kObjectKindStream: return Stream_SetProperty(device, inAddress, inDataSize, inData);
        case kObjectKindPlugIn:
        case kObjectKindNone:   break;
    }
    return kAudioHardwareUnsupportedOperationError;
}

#pragma mark - Loopback ring

// Only called while no device runs IO, so nothing reads or writes the ring concurrently.
static void Ring_Invalidate(void) {
    for (UInt32 i = 0; i < kRingFrames; i++) {
        atomic_store_explicit(&gRingSamples[i], 0.0f, memory_order_relaxed);
        atomic_store_explicit(&gRingSampleTimes[i], kInvalidSampleTime, memory_order_relaxed);
    }
    atomic_thread_fence(memory_order_release);
}

static UInt32 Ring_Slot(SInt64 inSampleTime) CA_REALTIME_API {
    return (UInt32)((UInt64)inSampleTime & kRingMask);
}

// Writer: the feed device's IO thread, the only thread that writes while IO runs.
static void Ring_Write(SInt64 inSampleTime, const Float32 *inFrames, UInt32 inFrameCount) CA_REALTIME_API {
    // 1. Invalidate every slot of the block, so no reader can pair a new sample with an old time.
    for (UInt32 i = 0; i < inFrameCount; i++) {
        atomic_store_explicit(&gRingSampleTimes[Ring_Slot(inSampleTime + i)], kInvalidSampleTime, memory_order_relaxed);
    }
    atomic_thread_fence(memory_order_release);
    // 2. Store the samples.
    for (UInt32 i = 0; i < inFrameCount; i++) {
        atomic_store_explicit(&gRingSamples[Ring_Slot(inSampleTime + i)], inFrames[i], memory_order_relaxed);
    }
    atomic_thread_fence(memory_order_release);
    // 3. Publish the sample time each slot now holds.
    for (UInt32 i = 0; i < inFrameCount; i++) {
        const SInt64 sampleTime = inSampleTime + i;
        atomic_store_explicit(&gRingSampleTimes[Ring_Slot(sampleTime)], sampleTime, memory_order_relaxed);
    }
}

// Reader: the microphone device's IO thread (any number of readers is fine; reads change nothing).
static void Ring_Read(SInt64 inSampleTime, Float32 *outFrames, UInt32 inFrameCount) CA_REALTIME_API {
    for (UInt32 i = 0; i < inFrameCount; i++) {
        const SInt64 sampleTime = inSampleTime + i;
        const UInt32 slot = Ring_Slot(sampleTime);
        if (atomic_load_explicit(&gRingSampleTimes[slot], memory_order_acquire) == sampleTime) {
            outFrames[i] = atomic_load_explicit(&gRingSamples[slot], memory_order_relaxed);
        } else {
            outFrames[i] = 0.0f;
        }
    }
    atomic_thread_fence(memory_order_acquire);
    // A sample is valid only if its slot still holds the same sample time after it was loaded;
    // otherwise the writer reused the slot meanwhile and the sample may belong to a later time.
    for (UInt32 i = 0; i < inFrameCount; i++) {
        const SInt64 sampleTime = inSampleTime + i;
        if (atomic_load_explicit(&gRingSampleTimes[Ring_Slot(sampleTime)], memory_order_relaxed) != sampleTime) {
            outFrames[i] = 0.0f;
        }
    }
}

static void ZeroFrames(Float32 *outFrames, UInt32 inFrameCount) CA_REALTIME_API {
    for (UInt32 i = 0; i < inFrameCount; i++) {
        outFrames[i] = 0.0f;
    }
}

#pragma mark - Basic operations

static void Driver_SetUp(void) {
    gLog = os_log_create("MosaicoCamMicrophone", "driver");
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    const Float64 hostTicksPerSecond = 1.0e9 * (Float64)timebase.denom / (Float64)timebase.numer;
    gHostTicksPerFrame = hostTicksPerSecond / kSampleRate;

    atomic_store_explicit(&gMicState.ioClientCount, 0, memory_order_relaxed);
    atomic_store_explicit(&gMicState.streamIsActive, 1, memory_order_relaxed);
    atomic_store_explicit(&gFeedState.ioClientCount, 0, memory_order_relaxed);
    atomic_store_explicit(&gFeedState.streamIsActive, 1, memory_order_relaxed);
    Ring_Invalidate();
}

// CFPlugIn factory, named in Info.plist (CFPlugInFactories).
__attribute__((visibility("default")))
void *MosaicoCamMicrophone_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID);

void *MosaicoCamMicrophone_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (inRequestedTypeUUID == NULL || !CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        return NULL;
    }
    pthread_once(&gSetUpOnce, Driver_SetUp);
    os_log_debug(gLog, "factory: returning driver %p", (const void *)gDriverRef);
    return gDriverRef;
}

static HRESULT Driver_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface) {
    os_log_debug(gLog, "QueryInterface called with %p (driver %p)", inDriver, (const void *)gDriverRef);
    if (inDriver != gDriverRef) {
        return kAudioHardwareBadObjectError;
    }
    if (outInterface == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    const CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (requested == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    HRESULT result = E_NOINTERFACE;
    os_log_debug(gLog, "QueryInterface from %p: %{public}s", inDriver,
           CFEqual(requested, IUnknownUUID) ? "IUnknown" : (CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID) ? "driver interface" : "other"));
    if (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID)) {
        atomic_fetch_add_explicit(&gRefCount, 1, memory_order_relaxed);
        *outInterface = gDriverRef;
        result = S_OK;
    } else {
        *outInterface = NULL;
    }
    CFRelease(requested);
    return result;
}

static ULONG Driver_AddRef(void *inDriver) {
    if (inDriver != gDriverRef) {
        return 0;
    }
    return atomic_fetch_add_explicit(&gRefCount, 1, memory_order_relaxed) + 1;
}

static ULONG Driver_Release(void *inDriver) {
    if (inDriver != gDriverRef) {
        return 0;
    }
    // The driver is static, so nothing is torn down when the count reaches zero.
    UInt32 count = atomic_load_explicit(&gRefCount, memory_order_relaxed);
    while (count > 0) {
        if (atomic_compare_exchange_weak_explicit(&gRefCount, &count, count - 1, memory_order_relaxed, memory_order_relaxed)) {
            return count - 1;
        }
    }
    return 0;
}

static OSStatus Driver_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    os_log_info(gLog, "Initialize from %p (driver %p), host %p", (const void *)inDriver, (const void *)gDriverRef, (const void *)inHost);
    if (inDriver != gDriverRef) {
        return kAudioHardwareBadObjectError;
    }
    pthread_once(&gSetUpOnce, Driver_SetUp);
    gHost = inHost;
    return kAudioHardwareNoError;
}

static OSStatus Driver_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription,
                                    const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID) {
    (void)inDescription;
    (void)inClientInfo;
    (void)outDeviceObjectID;
    return inDriver == gDriverRef ? kAudioHardwareUnsupportedOperationError : kAudioHardwareBadObjectError;
}

static OSStatus Driver_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDeviceObjectID;
    return inDriver == gDriverRef ? kAudioHardwareUnsupportedOperationError : kAudioHardwareBadObjectError;
}

static OSStatus ValidateDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) CA_REALTIME_API {
    return (inDriver == gDriverRef && DeviceForID(inDeviceObjectID) != NULL) ? kAudioHardwareNoError
                                                                            : kAudioHardwareBadObjectError;
}

static OSStatus Driver_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                       const AudioServerPlugInClientInfo *inClientInfo) {
    (void)inClientInfo;
    return ValidateDevice(inDriver, inDeviceObjectID);
}

static OSStatus Driver_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                          const AudioServerPlugInClientInfo *inClientInfo) {
    (void)inClientInfo;
    return ValidateDevice(inDriver, inDeviceObjectID);
}

// The devices never request configuration changes, so there is nothing to perform or abort.
static OSStatus Driver_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                        UInt64 inChangeAction, void *inChangeInfo) {
    (void)inChangeAction;
    (void)inChangeInfo;
    return ValidateDevice(inDriver, inDeviceObjectID);
}

static OSStatus Driver_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                      UInt64 inChangeAction, void *inChangeInfo) {
    (void)inChangeAction;
    (void)inChangeInfo;
    return ValidateDevice(inDriver, inDeviceObjectID);
}

#pragma mark - IO operations

static OSStatus Driver_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    const OSStatus valid = ValidateDevice(inDriver, inDeviceObjectID);
    if (valid != kAudioHardwareNoError) {
        return valid;
    }
    DeviceState *state = StateForDevice(DeviceForID(inDeviceObjectID));
    OSStatus result = kAudioHardwareNoError;
    pthread_mutex_lock(&gStateMutex);
    if (atomic_load_explicit(&state->ioClientCount, memory_order_relaxed) == UINT32_MAX) {
        result = kAudioHardwareIllegalOperationError;
    } else {
        if (gTotalIOClients == 0) {
            // Neither device runs: restart the shared clock and forget everything in the ring,
            // so old audio can never match the new timeline's sample times.
            Ring_Invalidate();
            atomic_store_explicit(&gAnchorHostTime, mach_absolute_time(), memory_order_release);
        }
        gTotalIOClients++;
        atomic_fetch_add_explicit(&state->ioClientCount, 1, memory_order_relaxed);
    }
    pthread_mutex_unlock(&gStateMutex);
    return result;
}

static OSStatus Driver_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    const OSStatus valid = ValidateDevice(inDriver, inDeviceObjectID);
    if (valid != kAudioHardwareNoError) {
        return valid;
    }
    DeviceState *state = StateForDevice(DeviceForID(inDeviceObjectID));
    OSStatus result = kAudioHardwareNoError;
    pthread_mutex_lock(&gStateMutex);
    if (atomic_load_explicit(&state->ioClientCount, memory_order_relaxed) == 0) {
        result = kAudioHardwareNotRunningError;
    } else {
        atomic_fetch_sub_explicit(&state->ioClientCount, 1, memory_order_relaxed);
        gTotalIOClients--;
    }
    pthread_mutex_unlock(&gStateMutex);
    return result;
}

// Both devices compute their time stamps from the same anchor, so equal sample times mean the
// same host time on both devices.
static OSStatus Driver_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                        Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed) CA_REALTIME_API {
    (void)inClientID;
    const OSStatus valid = ValidateDevice(inDriver, inDeviceObjectID);
    if (valid != kAudioHardwareNoError) {
        return valid;
    }
    const UInt64 anchor = atomic_load_explicit(&gAnchorHostTime, memory_order_acquire);
    const UInt64 now = HostTimeNow();
    const Float64 hostTicksPerPeriod = gHostTicksPerFrame * (Float64)kZeroTimeStampPeriod;
    const Float64 periods = (now > anchor && hostTicksPerPeriod > 0.0)
        ? floor((Float64)(now - anchor) / hostTicksPerPeriod)
        : 0.0;
    *outSampleTime = periods * (Float64)kZeroTimeStampPeriod;
    *outHostTime = anchor + (UInt64)(periods * hostTicksPerPeriod);
    *outSeed = 1;
    return kAudioHardwareNoError;
}

static OSStatus Driver_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                         UInt32 inOperationID, Boolean *outWillDo, Boolean *outWillDoInPlace) {
    (void)inClientID;
    const OSStatus valid = ValidateDevice(inDriver, inDeviceObjectID);
    if (valid != kAudioHardwareNoError) {
        return valid;
    }
    if (outWillDo == NULL || outWillDoInPlace == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    const DeviceInfo *device = DeviceForID(inDeviceObjectID);
    const bool willDo = device->isInput ? inOperationID == kAudioServerPlugInIOOperationReadInput
                                        : inOperationID == kAudioServerPlugInIOOperationWriteMix;
    *outWillDo = willDo;
    *outWillDoInPlace = true;
    return kAudioHardwareNoError;
}

static OSStatus Driver_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                        UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                        const AudioServerPlugInIOCycleInfo *inIOCycleInfo) CA_REALTIME_API {
    (void)inClientID;
    (void)inOperationID;
    (void)inIOBufferFrameSize;
    (void)inIOCycleInfo;
    return ValidateDevice(inDriver, inDeviceObjectID);
}

static SInt64 SampleTimeFromTimeStamp(Float64 inSampleTime) CA_REALTIME_API {
    return (SInt64)llround(inSampleTime);
}

static OSStatus Driver_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID,
                                     UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                     const AudioServerPlugInIOCycleInfo *inIOCycleInfo, void *ioMainBuffer,
                                     void *ioSecondaryBuffer) CA_REALTIME_API {
    (void)inClientID;
    (void)ioSecondaryBuffer;
    const OSStatus valid = ValidateDevice(inDriver, inDeviceObjectID);
    if (valid != kAudioHardwareNoError) {
        return valid;
    }
    const DeviceInfo *device = DeviceForID(inDeviceObjectID);
    if (inStreamObjectID != device->streamID) {
        return kAudioHardwareBadObjectError;
    }
    if (ioMainBuffer == NULL || inIOCycleInfo == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    Float32 *frames = (Float32 *)ioMainBuffer;
    const bool streamIsActive = atomic_load_explicit(&StateForDevice(device)->streamIsActive, memory_order_relaxed) != 0;

    if (device->isInput && inOperationID == kAudioServerPlugInIOOperationReadInput) {
        if (streamIsActive) {
            Ring_Read(SampleTimeFromTimeStamp(inIOCycleInfo->mInputTime.mSampleTime), frames, inIOBufferFrameSize);
        } else {
            ZeroFrames(frames, inIOBufferFrameSize);
        }
    } else if (!device->isInput && inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        if (streamIsActive) {
            Ring_Write(SampleTimeFromTimeStamp(inIOCycleInfo->mOutputTime.mSampleTime), frames, inIOBufferFrameSize);
        }
    }
    return kAudioHardwareNoError;
}

static OSStatus Driver_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID,
                                      UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                      const AudioServerPlugInIOCycleInfo *inIOCycleInfo) CA_REALTIME_API {
    (void)inClientID;
    (void)inOperationID;
    (void)inIOBufferFrameSize;
    (void)inIOCycleInfo;
    return ValidateDevice(inDriver, inDeviceObjectID);
}
