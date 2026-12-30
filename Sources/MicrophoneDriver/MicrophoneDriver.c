// The microphone through which other apps hear the old Mac's: an
// AudioServerPlugIn, which macOS loads into a process of its own.
//
// It has two devices on one clock. "Retarget Microphone" is what apps record
// from. The feed is hidden; Retarget plays the other Mac's sound into it, and
// the microphone gives back what was played for the same moment, or silence.
// So the driver needs no connection of its own to Retarget.
//
// The microphone is listed only while Retarget plays into the feed. Apps that
// keep an order of their own (Chrome) thus go back to their next one when it is
// not needed, and none is left with a silent one if Retarget quits.
//
// Both are mono 32-bit float at 48 kHz, and nothing about them can change.

#include "MicrophoneDriver.h"
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <string.h>

enum { kMicrophone = 2, kMicrophoneStream = 3, kFeed = 4, kFeedStream = 5 };
enum { kRingFrames = 65536, kClockPeriod = 16384 };

static double ticksPerFrame;
static uint64_t clockStart;
static atomic_int microphoneRunning, feedRunning;
static AudioServerPlugInHostRef pluginHost;

static Boolean isListed(void) { return atomic_load(&feedRunning) > 0; }

// MARK: Sound

// The last kRingFrames frames up to `written`, each at its time modulo the size.
static os_unfair_lock ringLock = OS_UNFAIR_LOCK_INIT;
static float ring[kRingFrames];
static int64_t written;

static void writeSound(int64_t time, const float *frames, int64_t count) {
    os_unfair_lock_lock(&ringLock);
    // Times nobody played for are silent, not what the ring held before.
    int64_t gap = time - written;
    if (gap > kRingFrames) gap = kRingFrames;
    for (int64_t t = time - (gap > 0 ? gap : 0); t < time; t++) ring[t % kRingFrames] = 0;
    for (int64_t i = 0; i < count; i++) ring[(time + i) % kRingFrames] = frames[i];
    if (time + count > written) written = time + count;
    os_unfair_lock_unlock(&ringLock);
}

static void readSound(int64_t time, float *frames, int64_t count) {
    os_unfair_lock_lock(&ringLock);
    for (int64_t i = 0; i < count; i++) {
        int64_t t = time + i;
        frames[i] = t >= 0 && t < written && t >= written - kRingFrames ? ring[t % kRingFrames] : 0;
    }
    os_unfair_lock_unlock(&ringLock);
}

// MARK: Properties

static AudioStreamBasicDescription format(void) {
    return (AudioStreamBasicDescription){
        .mSampleRate = kRetargetMicrophoneRate, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
        .mBytesPerPacket = 4, .mFramesPerPacket = 1, .mBytesPerFrame = 4, .mChannelsPerFrame = 1, .mBitsPerChannel = 32};
}

#define VALUE(type, ...) do { \
    if (capacity < sizeof(type)) return kAudioHardwareBadPropertySizeError; \
    *(type *)out = (__VA_ARGS__); *size = sizeof(type); return 0; } while (0)
#define EMPTY do { *size = 0; return 0; } while (0)

static OSStatus plugInProperty(const AudioObjectPropertyAddress *address, UInt32 qualifierSize, const void *qualifier,
                               UInt32 capacity, UInt32 *size, void *out) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass: VALUE(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass: VALUE(AudioClassID, kAudioPlugInClassID);
    case kAudioObjectPropertyOwner: VALUE(AudioObjectID, kAudioObjectUnknown);
    case kAudioObjectPropertyManufacturer: VALUE(CFStringRef, CFSTR("Retarget"));
    case kAudioPlugInPropertyResourceBundle: VALUE(CFStringRef, CFSTR(""));
    case kAudioPlugInPropertyBoxList: EMPTY;
    case kAudioObjectPropertyOwnedObjects:
    case kAudioPlugInPropertyDeviceList: {
        // As many as fit, as the header asks.
        const AudioObjectID devices[] = {kFeed, kMicrophone};
        UInt32 count = isListed() ? 2 : 1, room = capacity / sizeof(AudioObjectID);
        *size = (room < count ? room : count) * sizeof(AudioObjectID);
        memcpy(out, devices, *size);
        return 0;
    }
    case kAudioPlugInPropertyTranslateUIDToDevice: {
        CFStringRef uid = qualifierSize == sizeof(CFStringRef) && qualifier ? *(const CFStringRef *)qualifier : NULL;
        if (uid && isListed() && CFEqual(uid, CFSTR(kRetargetMicrophoneUID))) VALUE(AudioObjectID, kMicrophone);
        if (uid && CFEqual(uid, CFSTR(kRetargetFeedUID))) VALUE(AudioObjectID, kFeed);
        VALUE(AudioObjectID, kAudioObjectUnknown);
    }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus deviceProperty(Boolean isMicrophone, const AudioObjectPropertyAddress *address,
                               UInt32 capacity, UInt32 *size, void *out) {
    // The microphone has only an input side, the feed only an output side.
    Boolean hasScope = address->mScope == kAudioObjectPropertyScopeGlobal
        || address->mScope == (isMicrophone ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput);
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass: VALUE(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass: VALUE(AudioClassID, kAudioDeviceClassID);
    case kAudioObjectPropertyOwner: VALUE(AudioObjectID, kAudioObjectPlugInObject);
    case kAudioObjectPropertyName: VALUE(CFStringRef, isMicrophone ? CFSTR("Retarget Microphone") : CFSTR("Retarget Microphone Feed"));
    case kAudioObjectPropertyManufacturer: VALUE(CFStringRef, CFSTR("Retarget"));
    case kAudioDevicePropertyDeviceUID: VALUE(CFStringRef, isMicrophone ? CFSTR(kRetargetMicrophoneUID) : CFSTR(kRetargetFeedUID));
    case kAudioDevicePropertyModelUID: VALUE(CFStringRef, CFSTR("io.github.yhirose.retarget.microphone.model"));
    case kAudioDevicePropertyTransportType: VALUE(UInt32, kAudioDeviceTransportTypeVirtual);
    case kAudioDevicePropertyRelatedDevices: VALUE(AudioObjectID, isMicrophone ? kMicrophone : kFeed);
    case kAudioDevicePropertyClockDomain: VALUE(UInt32, 0);
    case kAudioDevicePropertyDeviceIsAlive: VALUE(UInt32, 1);
    case kAudioDevicePropertyDeviceIsRunning: VALUE(UInt32, atomic_load(isMicrophone ? &microphoneRunning : &feedRunning) > 0);
    case kAudioDevicePropertyDeviceCanBeDefaultDevice: VALUE(UInt32, isMicrophone && hasScope);
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: VALUE(UInt32, 0);
    case kAudioDevicePropertyIsHidden: VALUE(UInt32, !isMicrophone);
    case kAudioDevicePropertyLatency:
    case kAudioDevicePropertySafetyOffset: VALUE(UInt32, 0);
    case kAudioDevicePropertyZeroTimeStampPeriod: VALUE(UInt32, kClockPeriod);
    case kAudioDevicePropertyNominalSampleRate: VALUE(Float64, kRetargetMicrophoneRate);
    case kAudioDevicePropertyAvailableNominalSampleRates:
        VALUE(AudioValueRange, (AudioValueRange){kRetargetMicrophoneRate, kRetargetMicrophoneRate});
    case kAudioObjectPropertyControlList: EMPTY;
    case kAudioObjectPropertyOwnedObjects:
    case kAudioDevicePropertyStreams:
        if (!hasScope) EMPTY;
        VALUE(AudioObjectID, isMicrophone ? kMicrophoneStream : kFeedStream);
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus streamProperty(Boolean isMicrophone, const AudioObjectPropertyAddress *address,
                               UInt32 capacity, UInt32 *size, void *out) {
    switch (address->mSelector) {
    case kAudioObjectPropertyBaseClass: VALUE(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass: VALUE(AudioClassID, kAudioStreamClassID);
    case kAudioObjectPropertyOwner: VALUE(AudioObjectID, isMicrophone ? kMicrophone : kFeed);
    case kAudioObjectPropertyOwnedObjects: EMPTY;
    case kAudioStreamPropertyIsActive: VALUE(UInt32, 1);
    case kAudioStreamPropertyDirection: VALUE(UInt32, isMicrophone);  // 1: input
    case kAudioStreamPropertyTerminalType:
        VALUE(UInt32, isMicrophone ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeLine);
    case kAudioStreamPropertyStartingChannel: VALUE(UInt32, 1);
    case kAudioStreamPropertyLatency: VALUE(UInt32, 0);
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat: VALUE(AudioStreamBasicDescription, format());
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats:
        VALUE(AudioStreamRangedDescription, (AudioStreamRangedDescription){
            format(), {kRetargetMicrophoneRate, kRetargetMicrophoneRate}});
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus getProperty(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                            const AudioObjectPropertyAddress *address, UInt32 qualifierSize, const void *qualifier,
                            UInt32 capacity, UInt32 *size, void *out) {
    switch (object) {
    case kAudioObjectPlugInObject: return plugInProperty(address, qualifierSize, qualifier, capacity, size, out);
    case kMicrophone: case kFeed: return deviceProperty(object == kMicrophone, address, capacity, size, out);
    case kMicrophoneStream: case kFeedStream: return streamProperty(object == kMicrophoneStream, address, capacity, size, out);
    }
    return kAudioHardwareBadObjectError;
}

// The other questions about a property are answered by getting it, so there is
// one list of them. No value here is larger than this.
typedef union { AudioStreamRangedDescription largest; char bytes[64]; } AnyValue;

static OSStatus getPropertySize(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                                const AudioObjectPropertyAddress *address, UInt32 qualifierSize, const void *qualifier,
                                UInt32 *size) {
    AnyValue value;
    return getProperty(driver, object, client, address, qualifierSize, qualifier, sizeof value, size, &value);
}

static Boolean hasProperty(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                           const AudioObjectPropertyAddress *address) {
    UInt32 size;
    return getPropertySize(driver, object, client, address, 0, NULL, &size) == 0;
}

static OSStatus isPropertySettable(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                                   const AudioObjectPropertyAddress *address, Boolean *settable) {
    UInt32 size;
    *settable = false;
    return getPropertySize(driver, object, client, address, 0, NULL, &size);
}

static OSStatus setProperty(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                            const AudioObjectPropertyAddress *address, UInt32 qualifierSize, const void *qualifier,
                            UInt32 size, const void *value) {
    return kAudioHardwareUnsupportedOperationError;
}

// MARK: Running

static atomic_int *runningCount(AudioObjectID device) {
    return device == kMicrophone ? &microphoneRunning : device == kFeed ? &feedRunning : NULL;
}

// Told later, as macOS may be holding a lock of its own while it starts or stops a device.
static void listChanged(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        const AudioObjectPropertyAddress changed[] = {
            {kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain},
            {kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain}};
        pluginHost->PropertiesChanged(pluginHost, kAudioObjectPlugInObject, 2, changed);
    });
}

static OSStatus startIO(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client) {
    atomic_int *running = runningCount(device);
    if (!running) return kAudioHardwareBadObjectError;
    if (atomic_fetch_add(running, 1) == 0 && device == kFeed) listChanged();
    return 0;
}

static OSStatus stopIO(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client) {
    atomic_int *running = runningCount(device);
    if (!running) return kAudioHardwareBadObjectError;
    if (atomic_fetch_sub(running, 1) == 1 && device == kFeed) listChanged();
    return 0;
}

// The clock runs from when the driver was loaded and never restarts, so a time
// means the same moment on both devices, whichever started first.
static OSStatus getZeroTimeStamp(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client,
                                 Float64 *sampleTime, UInt64 *hostTime, UInt64 *seed) {
    uint64_t period = (uint64_t)((mach_absolute_time() - clockStart) / (ticksPerFrame * kClockPeriod));
    *sampleTime = (Float64)(period * kClockPeriod);
    *hostTime = clockStart + (uint64_t)(*sampleTime * ticksPerFrame);
    *seed = 1;
    return 0;
}

static OSStatus willDoIO(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client, UInt32 operation,
                         Boolean *willDo, Boolean *inPlace) {
    *willDo = operation == (device == kMicrophone ? kAudioServerPlugInIOOperationReadInput : kAudioServerPlugInIOOperationWriteMix);
    *inPlace = true;
    return 0;
}

static OSStatus beginOrEndIO(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client, UInt32 operation,
                             UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle) {
    return 0;
}

static OSStatus doIO(AudioServerPlugInDriverRef driver, AudioObjectID device, AudioObjectID stream, UInt32 client,
                     UInt32 operation, UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle, void *buffer, void *second) {
    if (operation == kAudioServerPlugInIOOperationReadInput && device == kMicrophone) {
        readSound((int64_t)cycle->mInputTime.mSampleTime, buffer, frames);
    } else if (operation == kAudioServerPlugInIOOperationWriteMix && device == kFeed) {
        writeSound((int64_t)cycle->mOutputTime.mSampleTime, buffer, frames);
    }
    return 0;
}

// MARK: The plug-in

static OSStatus initialize(AudioServerPlugInDriverRef driver, AudioServerPlugInHostRef host) {
    pluginHost = host;
    mach_timebase_info_data_t base;
    mach_timebase_info(&base);
    ticksPerFrame = 1e9 * base.denom / base.numer / kRetargetMicrophoneRate;
    clockStart = mach_absolute_time();
    return 0;
}

static OSStatus createDevice(AudioServerPlugInDriverRef driver, CFDictionaryRef description,
                             const AudioServerPlugInClientInfo *client, AudioObjectID *device) {
    return kAudioHardwareUnsupportedOperationError;
}
static OSStatus destroyDevice(AudioServerPlugInDriverRef driver, AudioObjectID device) {
    return kAudioHardwareUnsupportedOperationError;
}
static OSStatus clientChanged(AudioServerPlugInDriverRef driver, AudioObjectID device,
                              const AudioServerPlugInClientInfo *client) { return 0; }
static OSStatus configurationChanged(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt64 action,
                                     void *info) { return 0; }

static HRESULT queryInterface(void *driver, REFIID id, LPVOID *interface);
static ULONG retainOrRelease(void *driver) { return 1; }  // there is one, for as long as it is loaded

static AudioServerPlugInDriverInterface interface = {
    NULL, queryInterface, retainOrRelease, retainOrRelease, initialize, createDevice, destroyDevice,
    clientChanged, clientChanged, configurationChanged, configurationChanged,
    hasProperty, isPropertySettable, getPropertySize, getProperty, setProperty,
    startIO, stopIO, getZeroTimeStamp, willDoIO, beginOrEndIO, doIO, beginOrEndIO,
};
static AudioServerPlugInDriverInterface *driverObject = &interface;

static HRESULT queryInterface(void *driver, REFIID id, LPVOID *result) {
    CFUUIDRef uuid = CFUUIDCreateFromUUIDBytes(NULL, id);
    Boolean known = CFEqual(uuid, IUnknownUUID) || CFEqual(uuid, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(uuid);
    *result = known ? &driverObject : NULL;
    return known ? S_OK : E_NOINTERFACE;
}

__attribute__((visibility("default")))
void *RetargetMicrophone_Create(CFAllocatorRef allocator, CFUUIDRef type) {
    return CFEqual(type, kAudioServerPlugInTypeUUID) ? &driverObject : NULL;
}
