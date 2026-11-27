// driver_smoke.c
// SPDX-License-Identifier: MIT
//
// Host-side smoke test for MosaicoCamMicrophone.driver. It loads the built plug-in the way
// coreaudiod does (CFPlugIn and the factory named in Info.plist) and through dlopen/dlsym,
// initializes it with a stub host, checks its objects and properties, and runs the loopback
// through StartIO and DoIOOperation. It installs nothing and never talks to coreaudiod.
//
// Build and run with AudioDriver/Tests/run_smoke.sh.

#include <CoreAudio/AudioServerPlugIn.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define kExpectedPeriod 16384u
#define kRingFrames     32768u
#define kBlockFrames    512u

static int gChecks = 0;
static int gFailures = 0;

static void Check(bool inOK, const char *inFormat, ...) __attribute__((format(printf, 2, 3)));
static void Check(bool inOK, const char *inFormat, ...) {
    gChecks++;
    if (!inOK) {
        gFailures++;
    }
    printf("  %s ", inOK ? "ok  " : "FAIL");
    va_list args;
    va_start(args, inFormat);
    vprintf(inFormat, args);
    va_end(args);
    printf("\n");
}

static void Section(const char *inTitle) {
    printf("\n== %s\n", inTitle);
}

static const char *FourCC(UInt32 inValue, char outText[16]) {
    const unsigned char c[4] = {
        (unsigned char)(inValue >> 24), (unsigned char)(inValue >> 16), (unsigned char)(inValue >> 8), (unsigned char)inValue
    };
    bool printable = true;
    for (int i = 0; i < 4; i++) {
        if (c[i] < 32 || c[i] > 126) {
            printable = false;
        }
    }
    if (printable) {
        snprintf(outText, 16, "'%c%c%c%c'", c[0], c[1], c[2], c[3]);
    } else {
        snprintf(outText, 16, "%d", (int)inValue);
    }
    return outText;
}

#define FCC(value) FourCC((UInt32)(value), (char[16]){0})

#pragma mark - Stub host

static _Atomic(int) gPropertiesChangedCalls = 0;
static AudioObjectID gLastChangedObject = kAudioObjectUnknown;
static AudioObjectPropertySelector gLastChangedSelector = 0;

static OSStatus Host_PropertiesChanged(AudioServerPlugInHostRef inHost, AudioObjectID inObjectID, UInt32 inNumberAddresses,
                                       const AudioObjectPropertyAddress *inAddresses) {
    (void)inHost;
    atomic_fetch_add(&gPropertiesChangedCalls, 1);
    gLastChangedObject = inObjectID;
    gLastChangedSelector = inNumberAddresses > 0 ? inAddresses[0].mSelector : 0;
    return kAudioHardwareNoError;
}

static OSStatus Host_CopyFromStorage(AudioServerPlugInHostRef inHost, CFStringRef inKey, CFPropertyListRef *outData) {
    (void)inHost;
    (void)inKey;
    *outData = NULL;
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus Host_WriteToStorage(AudioServerPlugInHostRef inHost, CFStringRef inKey, CFPropertyListRef inData) {
    (void)inHost;
    (void)inKey;
    (void)inData;
    return kAudioHardwareNoError;
}

static OSStatus Host_DeleteFromStorage(AudioServerPlugInHostRef inHost, CFStringRef inKey) {
    (void)inHost;
    (void)inKey;
    return kAudioHardwareNoError;
}

static OSStatus Host_RequestDeviceConfigurationChange(AudioServerPlugInHostRef inHost, AudioObjectID inDeviceObjectID,
                                                      UInt64 inChangeAction, void *inChangeInfo) {
    (void)inHost;
    (void)inDeviceObjectID;
    (void)inChangeAction;
    (void)inChangeInfo;
    return kAudioHardwareNoError;
}

static const AudioServerPlugInHostInterface gHost = {
    .PropertiesChanged                = Host_PropertiesChanged,
    .CopyFromStorage                  = Host_CopyFromStorage,
    .WriteToStorage                   = Host_WriteToStorage,
    .DeleteFromStorage                = Host_DeleteFromStorage,
    .RequestDeviceConfigurationChange = Host_RequestDeviceConfigurationChange,
};

#pragma mark - Property helpers

static AudioServerPlugInDriverRef gDriver = NULL;

static AudioObjectPropertyAddress Address(AudioObjectPropertySelector inSelector, AudioObjectPropertyScope inScope) {
    const AudioObjectPropertyAddress address = { inSelector, inScope, kAudioObjectPropertyElementMain };
    return address;
}

static bool Has(AudioObjectID inObject, AudioObjectPropertySelector inSelector, AudioObjectPropertyScope inScope) {
    const AudioObjectPropertyAddress address = Address(inSelector, inScope);
    return (*gDriver)->HasProperty(gDriver, inObject, 0, &address) != 0;
}

static OSStatus SizeOf(AudioObjectID inObject, AudioObjectPropertySelector inSelector, AudioObjectPropertyScope inScope,
                     UInt32 *outSize) {
    const AudioObjectPropertyAddress address = Address(inSelector, inScope);
    return (*gDriver)->GetPropertyDataSize(gDriver, inObject, 0, &address, 0, NULL, outSize);
}

static OSStatus Get(AudioObjectID inObject, AudioObjectPropertySelector inSelector, AudioObjectPropertyScope inScope,
                    UInt32 inQualifierSize, const void *inQualifier, UInt32 inSize, void *outData, UInt32 *outSize) {
    const AudioObjectPropertyAddress address = Address(inSelector, inScope);
    UInt32 size = 0;
    const OSStatus status = (*gDriver)->GetPropertyData(gDriver, inObject, 0, &address, inQualifierSize, inQualifier,
                                                        inSize, &size, outData);
    if (outSize != NULL) {
        *outSize = size;
    }
    return status;
}

static OSStatus Set(AudioObjectID inObject, AudioObjectPropertySelector inSelector, AudioObjectPropertyScope inScope,
                    UInt32 inSize, const void *inData) {
    const AudioObjectPropertyAddress address = Address(inSelector, inScope);
    return (*gDriver)->SetPropertyData(gDriver, inObject, 0, &address, 0, NULL, inSize, inData);
}

static bool Settable(AudioObjectID inObject, AudioObjectPropertySelector inSelector, AudioObjectPropertyScope inScope) {
    const AudioObjectPropertyAddress address = Address(inSelector, inScope);
    Boolean settable = false;
    const OSStatus status = (*gDriver)->IsPropertySettable(gDriver, inObject, 0, &address, &settable);
    return status == kAudioHardwareNoError && settable;
}

static UInt32 GetU32(AudioObjectID inObject, AudioObjectPropertySelector inSelector, AudioObjectPropertyScope inScope,
                     OSStatus *outStatus) {
    UInt32 value = 0xFFFFFFFFu;
    UInt32 size = 0;
    const OSStatus status = Get(inObject, inSelector, inScope, 0, NULL, (UInt32)sizeof(value), &value, &size);
    if (outStatus != NULL) {
        *outStatus = status;
    }
    return value;
}

static Float64 GetF64(AudioObjectID inObject, AudioObjectPropertySelector inSelector, AudioObjectPropertyScope inScope) {
    Float64 value = -1.0;
    UInt32 size = 0;
    Get(inObject, inSelector, inScope, 0, NULL, (UInt32)sizeof(value), &value, &size);
    return value;
}

// Returns the string as UTF-8 in outText ("" on failure) and releases the CFString.
static const char *GetString(AudioObjectID inObject, AudioObjectPropertySelector inSelector, AudioObjectPropertyScope inScope,
                             char *outText, size_t inCapacity) {
    CFStringRef string = NULL;
    UInt32 size = 0;
    outText[0] = '\0';
    if (Get(inObject, inSelector, inScope, 0, NULL, (UInt32)sizeof(string), &string, &size) == kAudioHardwareNoError
        && string != NULL) {
        CFStringGetCString(string, outText, (CFIndex)inCapacity, kCFStringEncodingUTF8);
        CFRelease(string);
    }
    return outText;
}

static UInt32 GetIDs(AudioObjectID inObject, AudioObjectPropertySelector inSelector, AudioObjectPropertyScope inScope,
                     UInt32 inQualifierSize, const void *inQualifier, AudioObjectID *outIDs, UInt32 inMax) {
    UInt32 size = 0;
    if (Get(inObject, inSelector, inScope, inQualifierSize, inQualifier, inMax * (UInt32)sizeof(AudioObjectID), outIDs, &size)
        != kAudioHardwareNoError) {
        return 0xFFFFFFFFu;
    }
    return size / (UInt32)sizeof(AudioObjectID);
}

static AudioObjectID TranslateUID(const char *inUID) {
    CFStringRef uid = CFStringCreateWithCString(NULL, inUID, kCFStringEncodingUTF8);
    AudioObjectID device = 0xFFFFFFFFu;
    UInt32 size = 0;
    Get(kAudioObjectPlugInObject, kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal,
        (UInt32)sizeof(uid), &uid, (UInt32)sizeof(device), &device, &size);
    CFRelease(uid);
    return device;
}

static void DescribeFormat(const AudioStreamBasicDescription *inFormat, char *outText, size_t inCapacity) {
    snprintf(outText, inCapacity, "%.0f Hz, %u ch, %u-bit %s%s, %s, %u bytes/frame, flags 0x%x",
             inFormat->mSampleRate, (unsigned)inFormat->mChannelsPerFrame, (unsigned)inFormat->mBitsPerChannel,
             (inFormat->mFormatFlags & kAudioFormatFlagIsFloat) ? "float" : "int",
             (inFormat->mFormatFlags & kAudioFormatFlagIsPacked) ? " packed" : "",
             (inFormat->mFormatFlags & kAudioFormatFlagIsBigEndian) ? "big-endian" : "little-endian",
             (unsigned)inFormat->mBytesPerFrame, (unsigned)inFormat->mFormatFlags);
}

static bool IsExpectedFormat(const AudioStreamBasicDescription *inFormat) {
    return inFormat->mSampleRate == 48000.0 && inFormat->mFormatID == kAudioFormatLinearPCM
        && inFormat->mFormatFlags == kAudioFormatFlagsNativeFloatPacked && inFormat->mChannelsPerFrame == 1
        && inFormat->mBitsPerChannel == 32 && inFormat->mBytesPerFrame == 4 && inFormat->mBytesPerPacket == 4
        && inFormat->mFramesPerPacket == 1;
}

#pragma mark - IO helpers

static OSStatus DoIO(AudioObjectID inDevice, AudioObjectID inStream, UInt32 inClient, UInt32 inOperation, SInt64 inSampleTime,
                     Float32 *ioFrames, UInt32 inFrameCount) {
    AudioServerPlugInIOCycleInfo cycle;
    memset(&cycle, 0, sizeof(cycle));
    cycle.mIOCycleCounter = 1;
    cycle.mNominalIOBufferFrameSize = inFrameCount;
    cycle.mInputTime.mSampleTime = (Float64)inSampleTime;
    cycle.mInputTime.mFlags = kAudioTimeStampSampleTimeValid;
    cycle.mOutputTime.mSampleTime = (Float64)inSampleTime;
    cycle.mOutputTime.mFlags = kAudioTimeStampSampleTimeValid;
    return (*gDriver)->DoIOOperation(gDriver, inDevice, inStream, inClient, inOperation, inFrameCount, &cycle, ioFrames, NULL);
}

static bool AllZero(const Float32 *inFrames, UInt32 inCount) {
    for (UInt32 i = 0; i < inCount; i++) {
        if (inFrames[i] != 0.0f) {
            return false;
        }
    }
    return true;
}

#pragma mark - Concurrency stress

typedef struct {
    AudioObjectID mic, micStream, feed, feedStream;
    SInt64 start;
    UInt32 blocks;
    _Atomic(SInt64) writerHead;  // first sample time not yet written
    _Atomic(bool) writerDone;
} StressShared;

typedef struct {
    StressShared *shared;
    UInt32 seed;
    UInt64 reads, hits, zeros, mismatches;
} StressReader;

static Float32 StressValue(SInt64 inSampleTime) {
    return (Float32)(1 + (inSampleTime % 9973)); // never 0, exact in Float32
}

static void *StressWriter(void *inContext) {
    StressShared *shared = inContext;
    Float32 frames[256];
    for (UInt32 block = 0; block < shared->blocks; block++) {
        const SInt64 base = shared->start + (SInt64)block * 256;
        for (UInt32 i = 0; i < 256; i++) {
            frames[i] = StressValue(base + i);
        }
        DoIO(shared->feed, shared->feedStream, 2, kAudioServerPlugInIOOperationWriteMix, base, frames, 256);
        atomic_store_explicit(&shared->writerHead, base + 256, memory_order_release);
    }
    atomic_store(&shared->writerDone, true);
    return NULL;
}

static void *StressReaderThread(void *inContext) {
    StressReader *reader = inContext;
    StressShared *shared = reader->shared;
    Float32 frames[256];
    UInt32 rng = reader->seed;
    while (!atomic_load(&shared->writerDone)) {
        const SInt64 head = atomic_load_explicit(&shared->writerHead, memory_order_acquire);
        rng = rng * 1664525u + 1013904223u;
        // Alternate between recent data (should be present) and the oldest slots, which the
        // writer is overwriting right now (must be either correct or silent, never wrong).
        SInt64 start = (rng & 1u) ? head - 256 - (SInt64)((rng >> 8) % 4096u)
                                  : head - (SInt64)kRingFrames + (SInt64)((rng >> 8) % 1024u);
        if (start < shared->start) {
            start = shared->start;
        }
        DoIO(shared->mic, shared->micStream, 3, kAudioServerPlugInIOOperationReadInput, start, frames, 256);
        reader->reads++;
        for (UInt32 i = 0; i < 256; i++) {
            if (frames[i] == 0.0f) {
                reader->zeros++;
            } else if (frames[i] == StressValue(start + i)) {
                reader->hits++;
            } else {
                reader->mismatches++;
            }
        }
    }
    return NULL;
}

#pragma mark - Main

int main(int argc, char **argv) {
    if (argc != 2) {
        fprintf(stderr, "usage: %s path/to/MosaicoCamMicrophone.driver\n", argv[0]);
        return 2;
    }
    const char *bundlePath = argv[1];
    printf("MosaicoCam Microphone driver smoke test\nbundle: %s\n", bundlePath);

    // ------------------------------------------------------------------ loading
    Section("Loading the plug-in");
    CFURLRef bundleURL = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)bundlePath, (CFIndex)strlen(bundlePath), true);
    CFPlugInRef plugIn = CFPlugInCreate(NULL, bundleURL);
    Check(plugIn != NULL, "CFPlugInCreate opened the bundle");
    if (plugIn == NULL) {
        return 1;
    }
    CFArrayRef factories = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, plugIn);
    const CFIndex factoryCount = factories != NULL ? CFArrayGetCount(factories) : 0;
    Check(factoryCount == 1, "Info.plist registers %ld factory for kAudioServerPlugInTypeUUID", (long)factoryCount);
    if (factoryCount != 1) {
        return 1;
    }
    CFUUIDRef factoryUUID = CFArrayGetValueAtIndex(factories, 0);
    void *viaCFPlugIn = CFPlugInInstanceCreate(NULL, factoryUUID, kAudioServerPlugInTypeUUID);
    Check(viaCFPlugIn != NULL, "CFPlugInInstanceCreate returned the driver instance");

    CFURLRef executableURL = CFBundleCopyExecutableURL(CFPlugInGetBundle(plugIn));
    char executablePath[PATH_MAX];
    CFURLGetFileSystemRepresentation(executableURL, true, (UInt8 *)executablePath, sizeof(executablePath));
    void *image = dlopen(executablePath, RTLD_NOW | RTLD_LOCAL);
    Check(image != NULL, "dlopen(%s)", strrchr(executablePath, '/') + 1);
    typedef void *(*FactoryFunction)(CFAllocatorRef, CFUUIDRef);
    FactoryFunction factory = image != NULL ? (FactoryFunction)dlsym(image, "MosaicoCamMicrophone_Create") : NULL;
    Check(factory != NULL, "dlsym(MosaicoCamMicrophone_Create): factory is exported");
    if (factory == NULL) {
        return 1;
    }
    CFUUIDRef otherType = CFUUIDCreate(NULL);
    Check(factory(NULL, otherType) == NULL, "factory returns NULL for another plug-in type");
    CFRelease(otherType);
    void *instance = factory(NULL, kAudioServerPlugInTypeUUID);
    Check(instance != NULL && instance == viaCFPlugIn, "factory(kAudioServerPlugInTypeUUID) returns the same instance");

    IUnknownVTbl **unknown = (IUnknownVTbl **)instance;
    LPVOID driverInterface = NULL;
    HRESULT result = (*unknown)->QueryInterface(unknown, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &driverInterface);
    Check(result == S_OK && driverInterface != NULL, "QueryInterface(kAudioServerPlugInDriverInterfaceUUID)");
    LPVOID none = (LPVOID)1;
    CFUUIDRef randomUUID = CFUUIDCreate(NULL);
    result = (*unknown)->QueryInterface(unknown, CFUUIDGetUUIDBytes(randomUUID), &none);
    CFRelease(randomUUID);
    Check(result == E_NOINTERFACE && none == NULL, "QueryInterface(unknown UUID) = E_NOINTERFACE");
    gDriver = (AudioServerPlugInDriverRef)driverInterface;
    if (gDriver == NULL) {
        return 1;
    }
    Check((*gDriver)->Initialize(gDriver, &gHost) == kAudioHardwareNoError, "Initialize with a stub host");

    // ------------------------------------------------------------------ plug-in
    Section("Plug-in object");
    const AudioObjectID plugInID = kAudioObjectPlugInObject;
    char text[256];
    Check(GetU32(plugInID, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal, NULL) == kAudioPlugInClassID,
          "class = %s", FCC(GetU32(plugInID, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal, NULL)));
    Check(strcmp(GetString(plugInID, kAudioObjectPropertyManufacturer, kAudioObjectPropertyScopeGlobal, text, sizeof(text)),
                 "MosaicoCam") == 0, "manufacturer = \"%s\"", text);
    AudioObjectID ids[8];
    const UInt32 deviceCount = GetIDs(plugInID, kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, 0, NULL, ids, 8);
    Check(deviceCount == 2, "device list has %u devices: [%u, %u]", (unsigned)deviceCount, (unsigned)ids[0], (unsigned)ids[1]);
    const AudioClassID streamClass = kAudioStreamClassID;
    const AudioClassID deviceClass = kAudioDeviceClassID;
    Check(GetIDs(plugInID, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, 0, NULL, ids, 8) == 2,
          "owned objects = 2 devices");
    Check(GetIDs(plugInID, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, sizeof(deviceClass), &deviceClass, ids, 8) == 2,
          "owned objects qualified by device class = 2");
    Check(GetIDs(plugInID, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, sizeof(streamClass), &streamClass, ids, 8) == 0,
          "owned objects qualified by stream class = 0");
    Check(GetIDs(plugInID, kAudioPlugInPropertyBoxList, kAudioObjectPropertyScopeGlobal, 0, NULL, ids, 8) == 0, "box list is empty");
    Check(strcmp(GetString(plugInID, kAudioPlugInPropertyResourceBundle, kAudioObjectPropertyScopeGlobal, text, sizeof(text)), "") == 0,
          "resource bundle = \"\" (the plug-in bundle)");

    const AudioObjectID mic = TranslateUID("MosaicoCamMicrophone");
    const AudioObjectID feed = TranslateUID("MosaicoCamMicrophoneFeed");
    Check(mic != kAudioObjectUnknown && mic != 0xFFFFFFFFu, "TranslateUIDToDevice(\"MosaicoCamMicrophone\") = %u", (unsigned)mic);
    Check(feed != kAudioObjectUnknown && feed != 0xFFFFFFFFu && feed != mic,
          "TranslateUIDToDevice(\"MosaicoCamMicrophoneFeed\") = %u", (unsigned)feed);
    Check(TranslateUID("SomethingElse") == kAudioObjectUnknown, "TranslateUIDToDevice(unknown UID) = kAudioObjectUnknown");

    // ------------------------------------------------------------------ devices
    struct {
        AudioObjectID id;
        const char *name, *uid, *model;
        bool isInput;
        UInt32 hidden, canBeDefault, terminal;
    } expected[2] = {
        { mic, "MosaicoCam Microphone", "MosaicoCamMicrophone", "MosaicoCamMicrophoneModel", true, 0, 1, kAudioStreamTerminalTypeMicrophone },
        { feed, "MosaicoCam Microphone Feed", "MosaicoCamMicrophoneFeed", "MosaicoCamMicrophoneFeedModel", false, 1, 0, kAudioStreamTerminalTypeLine },
    };
    AudioObjectID streams[2] = { kAudioObjectUnknown, kAudioObjectUnknown };
    UInt32 clockDomains[2] = { 0, 0 };

    for (int d = 0; d < 2; d++) {
        const AudioObjectID dev = expected[d].id;
        const AudioObjectPropertyScope own = expected[d].isInput ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;
        const AudioObjectPropertyScope other = expected[d].isInput ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeInput;
        const AudioObjectPropertyScope global = kAudioObjectPropertyScopeGlobal;
        char title[96];
        snprintf(title, sizeof(title), "Device %u: %s", (unsigned)dev, expected[d].name);
        Section(title);

        Check(GetU32(dev, kAudioObjectPropertyClass, global, NULL) == kAudioDeviceClassID, "class = 'adev'");
        Check(GetU32(dev, kAudioObjectPropertyOwner, global, NULL) == plugInID, "owner = plug-in");
        Check(strcmp(GetString(dev, kAudioObjectPropertyName, global, text, sizeof(text)), expected[d].name) == 0, "name = \"%s\"", text);
        Check(strcmp(GetString(dev, kAudioObjectPropertyName, own, text, sizeof(text)), expected[d].name) == 0,
              "name also answers in the %s scope", expected[d].isInput ? "input" : "output");
        Check(strcmp(GetString(dev, kAudioObjectPropertyManufacturer, global, text, sizeof(text)), "MosaicoCam") == 0, "manufacturer = \"%s\"", text);
        Check(strcmp(GetString(dev, kAudioDevicePropertyDeviceUID, global, text, sizeof(text)), expected[d].uid) == 0, "UID = \"%s\"", text);
        Check(strcmp(GetString(dev, kAudioDevicePropertyModelUID, global, text, sizeof(text)), expected[d].model) == 0, "model UID = \"%s\"", text);
        Check(GetU32(dev, kAudioDevicePropertyTransportType, global, NULL) == kAudioDeviceTransportTypeVirtual,
              "transport type = %s", FCC(GetU32(dev, kAudioDevicePropertyTransportType, global, NULL)));
        Check(GetU32(dev, kAudioDevicePropertyIsHidden, global, NULL) == expected[d].hidden, "isHidden = %u", (unsigned)expected[d].hidden);
        Check(GetU32(dev, kAudioDevicePropertyDeviceCanBeDefaultDevice, own, NULL) == expected[d].canBeDefault,
              "can be default %s device = %u", expected[d].isInput ? "input" : "output", (unsigned)expected[d].canBeDefault);
        Check(GetU32(dev, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, own, NULL) == expected[d].canBeDefault,
              "can be default system device = %u", (unsigned)expected[d].canBeDefault);
        Check(GetU32(dev, kAudioDevicePropertyDeviceCanBeDefaultDevice, other, NULL) == 0,
              "can be default %s device = 0", expected[d].isInput ? "output" : "input");
        clockDomains[d] = GetU32(dev, kAudioDevicePropertyClockDomain, global, NULL);
        Check(clockDomains[d] != 0, "clock domain = 0x%08X", (unsigned)clockDomains[d]);
        Check(GetU32(dev, kAudioDevicePropertyDeviceIsAlive, global, NULL) == 1, "is alive = 1");
        Check(GetU32(dev, kAudioDevicePropertyDeviceIsRunning, global, NULL) == 0, "is running = 0 before StartIO");
        Check(GetU32(dev, kAudioDevicePropertyLatency, own, NULL) == 0, "latency = 0 frames");
        Check(GetU32(dev, kAudioDevicePropertySafetyOffset, own, NULL) == 0, "safety offset = 0 frames");
        Check(GetF64(dev, kAudioDevicePropertyNominalSampleRate, global) == 48000.0, "nominal sample rate = 48000");
        AudioValueRange rates[4];
        UInt32 size = 0;
        Get(dev, kAudioDevicePropertyAvailableNominalSampleRates, global, 0, NULL, sizeof(rates), rates, &size);
        Check(size == sizeof(AudioValueRange) && rates[0].mMinimum == 48000.0 && rates[0].mMaximum == 48000.0,
              "available sample rates = [48000-48000]");
        Check(GetU32(dev, kAudioDevicePropertyZeroTimeStampPeriod, global, NULL) == kExpectedPeriod, "zero time stamp period = %u",
              kExpectedPeriod);
        Check(GetIDs(dev, kAudioDevicePropertyStreams, global, 0, NULL, ids, 8) == 1, "streams (global scope) = 1");
        Check(GetIDs(dev, kAudioDevicePropertyStreams, own, 0, NULL, ids, 8) == 1, "streams (%s scope) = 1: [%u]",
              expected[d].isInput ? "input" : "output", (unsigned)ids[0]);
        streams[d] = ids[0];
        Check(GetIDs(dev, kAudioDevicePropertyStreams, other, 0, NULL, ids, 8) == 0, "streams (%s scope) = 0",
              expected[d].isInput ? "output" : "input");
        Check(GetIDs(dev, kAudioObjectPropertyOwnedObjects, global, 0, NULL, ids, 8) == 1 && ids[0] == streams[d], "owned objects = its stream");
        Check(GetIDs(dev, kAudioObjectPropertyControlList, global, 0, NULL, ids, 8) == 0, "controls = none");
        {
            // The HAL reads an empty property with no buffer at all (NULL, 0 bytes); refusing
            // that call made it drop the devices.
            const AudioObjectPropertyAddress controls = { kAudioObjectPropertyControlList, global, kAudioObjectPropertyElementMain };
            UInt32 got = 99;
            const OSStatus st = (*gDriver)->GetPropertyData(gDriver, dev, 0, &controls, 0, NULL, 0, &got, NULL);
            Check(st == 0 && got == 0, "controls read with no buffer: status %d, size %u", (int)st, (unsigned)got);
            const AudioObjectPropertyAddress streamsOther = { kAudioDevicePropertyStreams, other, kAudioObjectPropertyElementMain };
            got = 99;
            const OSStatus st2 = (*gDriver)->GetPropertyData(gDriver, dev, 0, &streamsOther, 0, NULL, 0, &got, NULL);
            Check(st2 == 0 && got == 0, "other-scope streams read with no buffer: status %d, size %u", (int)st2, (unsigned)got);
        }
        Check(GetIDs(dev, kAudioDevicePropertyRelatedDevices, global, 0, NULL, ids, 8) == 1 && ids[0] == dev, "related devices = itself");
        UInt32 stereo[2] = { 0, 0 };
        Get(dev, kAudioDevicePropertyPreferredChannelsForStereo, own, 0, NULL, sizeof(stereo), stereo, &size);
        Check(stereo[0] == 1 && stereo[1] == 1, "preferred stereo channels = [%u, %u]", (unsigned)stereo[0], (unsigned)stereo[1]);
        AudioChannelLayout layout;
        memset(&layout, 0, sizeof(layout));
        Get(dev, kAudioDevicePropertyPreferredChannelLayout, own, 0, NULL, sizeof(layout), &layout, &size);
        Check(layout.mNumberChannelDescriptions == 1 && layout.mChannelDescriptions[0].mChannelLabel == kAudioChannelLabel_Mono,
              "preferred channel layout = 1 channel, label Mono");

        // Wrong scope and wrong object.
        UInt32 dummy = 0;
        Check(!Has(dev, kAudioDevicePropertyPreferredChannelsForStereo, other),
              "HasProperty(preferred stereo channels, %s scope) = false", expected[d].isInput ? "output" : "input");
        // coreaudiod asks for latency and safety offset in both directions and drops a device
        // that refuses either: the other direction answers 0.
        Check(GetU32(dev, kAudioDevicePropertyLatency, other, NULL) == 0, "latency in the %s scope = 0",
              expected[d].isInput ? "output" : "input");
        Check(SizeOf(dev, kAudioDevicePropertySafetyOffset, other, &dummy) == 0 && GetU32(dev, kAudioDevicePropertySafetyOffset, other, NULL) == 0,
              "safety offset in the %s scope = 0", expected[d].isInput ? "output" : "input");
        Check(SizeOf(dev, kAudioDevicePropertyPreferredChannelLayout, other, &dummy) == kAudioHardwareUnknownPropertyError,
              "channel layout in the %s scope -> 'who?'", expected[d].isInput ? "output" : "input");
        Check(SizeOf(dev, kAudioPlugInPropertyDeviceList, global, &dummy) == kAudioHardwareUnknownPropertyError,
              "a plug-in property on the device -> 'who?'");
        Check(SizeOf(dev, kAudioStreamPropertyDirection, global, &dummy) == kAudioHardwareUnknownPropertyError,
              "a stream property on the device -> 'who?'");
        Check(Settable(dev, kAudioDevicePropertyNominalSampleRate, global), "nominal sample rate is settable");
        Check(!Settable(dev, kAudioObjectPropertyName, global), "name is not settable");
        const Float64 rate48 = 48000.0, rate44 = 44100.0;
        Check(Set(dev, kAudioDevicePropertyNominalSampleRate, global, sizeof(rate48), &rate48) == kAudioHardwareNoError,
              "set nominal sample rate 48000 -> ok");
        Check(Set(dev, kAudioDevicePropertyNominalSampleRate, global, sizeof(rate44), &rate44) == kAudioDeviceUnsupportedFormatError,
              "set nominal sample rate 44100 -> '!dat'");
        UInt32 smallBuffer = 0;
        Check(Get(dev, kAudioDevicePropertyNominalSampleRate, global, 0, NULL, sizeof(smallBuffer), &smallBuffer, &size)
              == kAudioHardwareBadPropertySizeError, "4-byte buffer for the Float64 sample rate -> '!siz'");

        // Stream.
        const AudioObjectID stream = streams[d];
        Check(GetU32(stream, kAudioObjectPropertyClass, global, NULL) == kAudioStreamClassID, "stream %u: class = 'astr'", (unsigned)stream);
        Check(GetU32(stream, kAudioObjectPropertyOwner, global, NULL) == dev, "stream owner = device");
        Check(GetU32(stream, kAudioStreamPropertyDirection, global, NULL) == (expected[d].isInput ? 1u : 0u), "stream direction = %u (%s)",
              expected[d].isInput ? 1u : 0u, expected[d].isInput ? "input" : "output");
        Check(GetU32(stream, kAudioStreamPropertyTerminalType, global, NULL) == expected[d].terminal, "stream terminal type = %s",
              FCC(expected[d].terminal));
        Check(GetU32(stream, kAudioStreamPropertyStartingChannel, global, NULL) == 1, "stream starting channel = 1");
        Check(GetU32(stream, kAudioStreamPropertyLatency, global, NULL) == 0, "stream latency = 0");
        Check(GetU32(stream, kAudioStreamPropertyIsActive, global, NULL) == 1, "stream is active = 1");
        AudioStreamBasicDescription format;
        memset(&format, 0, sizeof(format));
        Get(stream, kAudioStreamPropertyVirtualFormat, global, 0, NULL, sizeof(format), &format, &size);
        DescribeFormat(&format, text, sizeof(text));
        Check(size == sizeof(format) && IsExpectedFormat(&format), "virtual format = %s", text);
        memset(&format, 0, sizeof(format));
        Get(stream, kAudioStreamPropertyPhysicalFormat, global, 0, NULL, sizeof(format), &format, &size);
        Check(size == sizeof(format) && IsExpectedFormat(&format), "physical format = same");
        AudioStreamRangedDescription ranged[4];
        Get(stream, kAudioStreamPropertyAvailableVirtualFormats, global, 0, NULL, sizeof(ranged), ranged, &size);
        Check(size == sizeof(ranged[0]) && IsExpectedFormat(&ranged[0].mFormat) && ranged[0].mSampleRateRange.mMinimum == 48000.0
              && ranged[0].mSampleRateRange.mMaximum == 48000.0, "available virtual formats = that one format");
        Get(stream, kAudioStreamPropertyAvailablePhysicalFormats, global, 0, NULL, sizeof(ranged), ranged, &size);
        Check(size == sizeof(ranged[0]) && IsExpectedFormat(&ranged[0].mFormat), "available physical formats = that one format");
        Check(Settable(stream, kAudioStreamPropertyVirtualFormat, global) && Settable(stream, kAudioStreamPropertyIsActive, global),
              "virtual format and is-active are settable");
        AudioStreamBasicDescription stereoFormat = ranged[0].mFormat;
        stereoFormat.mChannelsPerFrame = 2;
        stereoFormat.mBytesPerFrame = stereoFormat.mBytesPerPacket = 8;
        Check(Set(stream, kAudioStreamPropertyVirtualFormat, global, sizeof(ranged[0].mFormat), &ranged[0].mFormat) == kAudioHardwareNoError,
              "set the same format -> ok");
        Check(Set(stream, kAudioStreamPropertyVirtualFormat, global, sizeof(stereoFormat), &stereoFormat) == kAudioDeviceUnsupportedFormatError,
              "set a stereo format -> '!dat'");
        Check(SizeOf(stream, kAudioDevicePropertyDeviceUID, global, &dummy) == kAudioHardwareUnknownPropertyError,
              "a device property on the stream -> 'who?'");
    }

    Section("Both devices");
    Check(clockDomains[0] == clockDomains[1], "same clock domain on both devices (0x%08X)", (unsigned)clockDomains[0]);
    UInt32 dummySize = 0;
    Check(SizeOf(99, kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, &dummySize) == kAudioHardwareBadObjectError,
          "unknown object ID -> '!obj'");
    Check(!Has(99, kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal), "HasProperty on unknown object = false");

    // ------------------------------------------------------------------ IO
    Section("IO");
    const AudioObjectID micStream = streams[0];
    const AudioObjectID feedStream = streams[1];
    Boolean willDo = false, inPlace = false;
    (*gDriver)->WillDoIOOperation(gDriver, mic, 1, kAudioServerPlugInIOOperationReadInput, &willDo, &inPlace);
    Check(willDo && inPlace, "microphone does ReadInput in place");
    (*gDriver)->WillDoIOOperation(gDriver, mic, 1, kAudioServerPlugInIOOperationWriteMix, &willDo, &inPlace);
    Check(!willDo, "microphone does not do WriteMix");
    (*gDriver)->WillDoIOOperation(gDriver, feed, 2, kAudioServerPlugInIOOperationWriteMix, &willDo, &inPlace);
    Check(willDo && inPlace, "feed does WriteMix in place");
    (*gDriver)->WillDoIOOperation(gDriver, feed, 2, kAudioServerPlugInIOOperationReadInput, &willDo, &inPlace);
    Check(!willDo, "feed does not do ReadInput");

    Check((*gDriver)->StopIO(gDriver, mic, 1) == kAudioHardwareNotRunningError, "StopIO before StartIO -> 'stop'");
    Check((*gDriver)->StartIO(gDriver, mic, 1) == kAudioHardwareNoError, "StartIO(microphone, client 1)");
    Check((*gDriver)->StartIO(gDriver, feed, 2) == kAudioHardwareNoError, "StartIO(feed, client 2)");
    Check(GetU32(mic, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, NULL) == 1
          && GetU32(feed, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, NULL) == 1, "both devices are running");

    Float64 micSample = -1, feedSample = -2;
    UInt64 micHost = 0, feedHost = 1, seed = 0;
    (*gDriver)->GetZeroTimeStamp(gDriver, mic, 1, &micSample, &micHost, &seed);
    (*gDriver)->GetZeroTimeStamp(gDriver, feed, 2, &feedSample, &feedHost, &seed);
    const UInt64 now = mach_absolute_time();
    Check(micSample == feedSample && micHost == feedHost, "zero time stamps match: sample %.0f, host %llu on both", micSample,
          (unsigned long long)micHost);
    Check(fmod(micSample, kExpectedPeriod) == 0.0 && micHost <= now, "zero time stamp is on a period boundary and not in the future");
    usleep(360000); // a bit more than one period (16384 frames = 341 ms)
    Float64 laterSample = -1;
    UInt64 laterHost = 0;
    (*gDriver)->GetZeroTimeStamp(gDriver, mic, 1, &laterSample, &laterHost, &seed);
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    const double periodSeconds = (double)(laterHost - micHost) * timebase.numer / timebase.denom / 1e9;
    Check(laterSample == micSample + kExpectedPeriod, "after 360 ms: sample time advanced by one period (%.0f -> %.0f)", micSample,
          laterSample);
    Check(fabs(periodSeconds - kExpectedPeriod / 48000.0) < 1e-6, "host time advanced by %.6f s (16384 / 48000 = %.6f s)", periodSeconds,
          kExpectedPeriod / 48000.0);
    AudioServerPlugInIOCycleInfo cycle;
    memset(&cycle, 0, sizeof(cycle));
    Check((*gDriver)->BeginIOOperation(gDriver, mic, 1, kAudioServerPlugInIOOperationReadInput, kBlockFrames, &cycle) == kAudioHardwareNoError
          && (*gDriver)->EndIOOperation(gDriver, mic, 1, kAudioServerPlugInIOOperationReadInput, kBlockFrames, &cycle) == kAudioHardwareNoError,
          "BeginIOOperation / EndIOOperation");

    Section("Loopback");
    const SInt64 T = (SInt64)laterSample + 4096;
    Float32 ramp[kBlockFrames], frames[kBlockFrames];
    for (UInt32 i = 0; i < kBlockFrames; i++) {
        ramp[i] = (Float32)(i + 1) / (Float32)kBlockFrames; // 1/512 ... 1.0
    }
    memcpy(frames, ramp, sizeof(frames));
    Check(DoIO(feed, feedStream, 2, kAudioServerPlugInIOOperationWriteMix, T, frames, kBlockFrames) == kAudioHardwareNoError,
          "WriteMix %u frames of a ramp at sample time T = %lld on the feed", kBlockFrames, (long long)T);
    memset(frames, 0xFF, sizeof(frames));
    DoIO(mic, micStream, 1, kAudioServerPlugInIOOperationReadInput, T, frames, kBlockFrames);
    Check(memcmp(frames, ramp, sizeof(ramp)) == 0, "ReadInput at T on the microphone: identical (first %.6f, last %.6f)", (double)frames[0],
          (double)frames[kBlockFrames - 1]);
    memset(frames, 0xFF, sizeof(frames));
    DoIO(mic, micStream, 4, kAudioServerPlugInIOOperationReadInput, T, frames, kBlockFrames);
    Check(memcmp(frames, ramp, sizeof(ramp)) == 0, "a second reader at T gets the same frames (reads do not consume)");
    memset(frames, 0xFF, sizeof(frames));
    DoIO(mic, micStream, 1, kAudioServerPlugInIOOperationReadInput, T + 256, frames, kBlockFrames);
    Check(memcmp(frames, ramp + 256, 256 * sizeof(Float32)) == 0 && AllZero(frames + 256, 256),
          "ReadInput at T+256: 256 ramp frames, then 256 zeros");
    memset(frames, 0xFF, sizeof(frames));
    DoIO(mic, micStream, 1, kAudioServerPlugInIOOperationReadInput, T + 100000, frames, kBlockFrames);
    Check(AllZero(frames, kBlockFrames), "ReadInput at T+100000 (nothing written): all zeros");
    memset(frames, 0xFF, sizeof(frames));
    DoIO(mic, micStream, 1, kAudioServerPlugInIOOperationReadInput, T - (SInt64)kBlockFrames, frames, kBlockFrames);
    Check(AllZero(frames, kBlockFrames), "ReadInput at T-512 (nothing written): all zeros");

    Float32 other[kBlockFrames];
    for (UInt32 i = 0; i < kBlockFrames; i++) {
        other[i] = -ramp[i];
    }
    memcpy(frames, other, sizeof(frames));
    DoIO(feed, feedStream, 2, kAudioServerPlugInIOOperationWriteMix, T + kRingFrames, frames, kBlockFrames);
    memset(frames, 0xFF, sizeof(frames));
    DoIO(mic, micStream, 1, kAudioServerPlugInIOOperationReadInput, T, frames, kBlockFrames);
    Check(AllZero(frames, kBlockFrames), "after a write at T+%u (same ring slots), ReadInput at T: zeros, not stale audio", kRingFrames);
    memset(frames, 0xFF, sizeof(frames));
    DoIO(mic, micStream, 1, kAudioServerPlugInIOOperationReadInput, T + kRingFrames, frames, kBlockFrames);
    Check(memcmp(frames, other, sizeof(other)) == 0, "ReadInput at T+%u: the new frames", kRingFrames);

    const UInt32 inactive = 0, active = 1;
    const int changedBefore = atomic_load(&gPropertiesChangedCalls);
    Set(micStream, kAudioStreamPropertyIsActive, kAudioObjectPropertyScopeGlobal, sizeof(inactive), &inactive);
    memset(frames, 0xFF, sizeof(frames));
    DoIO(mic, micStream, 1, kAudioServerPlugInIOOperationReadInput, T + kRingFrames, frames, kBlockFrames);
    Check(AllZero(frames, kBlockFrames), "inactive microphone stream reads zeros");
    Check(atomic_load(&gPropertiesChangedCalls) == changedBefore + 1 && gLastChangedObject == micStream
          && gLastChangedSelector == kAudioStreamPropertyIsActive, "host was told the stream's is-active changed");
    Set(micStream, kAudioStreamPropertyIsActive, kAudioObjectPropertyScopeGlobal, sizeof(active), &active);
    DoIO(mic, micStream, 1, kAudioServerPlugInIOOperationReadInput, T + kRingFrames, frames, kBlockFrames);
    Check(memcmp(frames, other, sizeof(other)) == 0, "active again: the frames are back");
    Check(DoIO(mic, feedStream, 1, kAudioServerPlugInIOOperationReadInput, T, frames, kBlockFrames) == kAudioHardwareBadObjectError,
          "DoIOOperation with the other device's stream -> '!obj'");

    Section("Concurrency (1 writer, 2 readers)");
    StressShared shared = {
        .mic = mic, .micStream = micStream, .feed = feed, .feedStream = feedStream,
        .start = T + 2 * (SInt64)kRingFrames, .blocks = 60000,
    };
    atomic_init(&shared.writerHead, shared.start);
    atomic_init(&shared.writerDone, false);
    StressReader readers[2] = { { &shared, 12345u, 0, 0, 0, 0 }, { &shared, 67890u, 0, 0, 0, 0 } };
    pthread_t writerThread, readerThreads[2];
    pthread_create(&readerThreads[0], NULL, StressReaderThread, &readers[0]);
    pthread_create(&readerThreads[1], NULL, StressReaderThread, &readers[1]);
    pthread_create(&writerThread, NULL, StressWriter, &shared);
    pthread_join(writerThread, NULL);
    pthread_join(readerThreads[0], NULL);
    pthread_join(readerThreads[1], NULL);
    const UInt64 reads = readers[0].reads + readers[1].reads;
    const UInt64 hits = readers[0].hits + readers[1].hits;
    const UInt64 zeros = readers[0].zeros + readers[1].zeros;
    const UInt64 mismatches = readers[0].mismatches + readers[1].mismatches;
    Check(mismatches == 0 && hits > 0,
          "%u blocks written; %llu reads: %llu frames correct, %llu silent (slot reused or not yet written), %llu wrong",
          shared.blocks, (unsigned long long)reads, (unsigned long long)hits, (unsigned long long)zeros,
          (unsigned long long)mismatches);

    Section("Stopping");
    Check((*gDriver)->StopIO(gDriver, mic, 1) == kAudioHardwareNoError && (*gDriver)->StopIO(gDriver, feed, 2) == kAudioHardwareNoError,
          "StopIO on both devices");
    Check(GetU32(mic, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, NULL) == 0
          && GetU32(feed, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, NULL) == 0, "neither device is running");
    Check((*gDriver)->StopIO(gDriver, feed, 2) == kAudioHardwareNotRunningError, "extra StopIO -> 'stop'");
    Check((*gDriver)->StartIO(gDriver, mic, 1) == kAudioHardwareNoError, "StartIO(microphone) again: new clock, ring cleared");
    memset(frames, 0xFF, sizeof(frames));
    DoIO(mic, micStream, 1, kAudioServerPlugInIOOperationReadInput, T + kRingFrames, frames, kBlockFrames);
    Check(AllZero(frames, kBlockFrames), "ReadInput at a sample time written before the restart: zeros");
    (*gDriver)->StopIO(gDriver, mic, 1);

    (*unknown)->Release(unknown);
    CFRelease(executableURL);
    CFRelease(factories);
    CFRelease(bundleURL);

    printf("\n%d checks, %d failed\n", gChecks, gFailures);
    return gFailures == 0 ? 0 : 1;
}
