#include "RetinaLinkAudioDriver.h"
#include <CoreAudio/AudioHardware.h>
#include <stddef.h>

#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifndef RETINALINK_AUDIO_BUNDLE_ID
#define RETINALINK_AUDIO_BUNDLE_ID "dev.retinalink.audio"
#endif

enum {
    PlugIn = kAudioObjectPlugInObject, Device = 2, Stream = 3, Volume = 4, Mute = 5,
    SampleRate = 48000, Capacity = 16384, FrameBytes = 4
};

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2 && ATOMIC_INT_LOCK_FREE == 2,
               "Audio callbacks require lock-free atomics");
_Static_assert((Capacity & (Capacity - 1)) == 0, "The ring capacity must be a power of two");

typedef struct {
    uint64_t timestamp;
    uint64_t generation;
    uint8_t pcm[FrameBytes];
} AudioFrame;

// WriteMix is the sole producer. HAL property requests serialize consumption
// with state changes. Neither side writes slots owned by the other side.
static AudioFrame ring[Capacity];
static _Atomic unsigned long long readCursor, writeCursor, lifecycle, anchorTicks, dropGeneration, droppedFrames;
static _Atomic unsigned ioClients, references = 0;
static _Atomic unsigned long long clockSeed = 1;
static _Atomic uint32_t streamActive = 1;

static pthread_mutex_t control = PTHREAD_MUTEX_INITIALIZER;
static CFStringRef deviceName;
static pid_t owner;
static double volume = 0.5;
static bool muted;
static double timeoutSeconds = 3;
static uint64_t lastContact;
static uint32_t timebaseNumer = 1, timebaseDenom = 1;
static double nanosPerTick = 1;
static dispatch_queue_t notifications;
static dispatch_source_t watchdogTimer;
static AudioServerPlugInHostRef host;

static AudioServerPlugInDriverInterface driverInterface;
static AudioServerPlugInDriverInterface *interfacePointer = &driverInterface;

static const AudioStreamBasicDescription stereo = {
    .mSampleRate = SampleRate, .mFormatID = kAudioFormatLinearPCM,
    .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked,
    .mBytesPerPacket = 8, .mFramesPerPacket = 1, .mBytesPerFrame = 8, .mChannelsPerFrame = 2,
    .mBitsPerChannel = 32
};
static const AudioServerPlugInCustomPropertyInfo custom[] = {
    { kRetinaLinkAudioPropertyConfig, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, 0 },
    { kRetinaLinkAudioPropertyDrainPCM, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, 0 },
    { kRetinaLinkAudioPropertyHeartbeat, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, 0 }
};

enum Change { ListChanged = 1, NameChanged = 2, VolumeChanged = 4, MuteChanged = 8, RunningChanged = 16, StreamChanged = 32 };

static void notify(void *context) {
    unsigned changes = (unsigned)(uintptr_t)context;
    pthread_mutex_lock(&control);
    AudioServerPlugInHostRef currentHost = host;
    pthread_mutex_unlock(&control);
    if (currentHost == NULL || currentHost->PropertiesChanged == NULL) return;

    const struct {
        unsigned flag;
        AudioObjectID object;
        AudioObjectPropertySelector selectors[2];
        UInt32 count;
    } batch[] = {
        { ListChanged, PlugIn, { kAudioPlugInPropertyDeviceList, kAudioObjectPropertyOwnedObjects }, 2 },
        { NameChanged, Device, { kAudioObjectPropertyName, 0 }, 1 },
        { VolumeChanged, Volume, { kAudioLevelControlPropertyScalarValue, kAudioLevelControlPropertyDecibelValue }, 2 },
        { MuteChanged, Mute, { kAudioBooleanControlPropertyValue, 0 }, 1 },
        { RunningChanged, Device, { kAudioDevicePropertyDeviceIsRunning, kAudioDevicePropertyDeviceIsRunningSomewhere }, 2 },
        { StreamChanged, Stream, { kAudioStreamPropertyIsActive, 0 }, 1 }
    };
    for (size_t i = 0; i < sizeof(batch) / sizeof(batch[0]); ++i) {
        if (!(changes & batch[i].flag)) continue;
        AudioObjectPropertyAddress addresses[2];
        for (UInt32 j = 0; j < batch[i].count; ++j) {
            addresses[j] = (AudioObjectPropertyAddress){
                batch[i].selectors[j], kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
            };
        }
        currentHost->PropertiesChanged(currentHost, batch[i].object, batch[i].count, addresses);
    }
}

static void deliverChanges(unsigned changes) {
    if (changes && notifications) dispatch_async_f(notifications, (void *)(uintptr_t)changes, notify);
}

static bool active(void) {
    return (atomic_load_explicit(&lifecycle, memory_order_acquire) & 1) != 0;
}

static bool running(void) {
    return active() && atomic_load_explicit(&ioClients, memory_order_relaxed) > 0;
}

// Called with control held. An in-flight producer can finish its old batch;
// the generation stored with each frame keeps it out of the new session.
static void setActive(bool enabled) {
    uint64_t next = atomic_load_explicit(&lifecycle, memory_order_relaxed) + 1;
    if (enabled) {
        atomic_store_explicit(&anchorTicks, mach_absolute_time(), memory_order_relaxed);
        atomic_fetch_add_explicit(&clockSeed, 1, memory_order_release);
        atomic_store_explicit(&streamActive, 1, memory_order_relaxed);
    }
    atomic_store_explicit(&lifecycle, next, memory_order_release);
    atomic_store_explicit(&readCursor, atomic_load_explicit(&writeCursor, memory_order_acquire), memory_order_release);
    if (!enabled) {
        owner = 0;
        if (watchdogTimer) dispatch_source_set_timer(watchdogTimer, DISPATCH_TIME_FOREVER, 0, 0);
    }
}

static void watchdog(void *unused) {
    (void)unused;
    pthread_mutex_lock(&control);
    bool expired = active() && (double)(mach_absolute_time() - lastContact) * nanosPerTick >= timeoutSeconds * 1e9;
    if (expired) setActive(false);
    pthread_mutex_unlock(&control);
    if (expired) notify((void *)(uintptr_t)ListChanged);
}

static double bounded(double value, double minimum, double maximum) {
    return value < minimum ? minimum : value > maximum ? maximum : value;
}

static bool number(CFTypeRef value, double *result) {
    return value && CFGetTypeID(value) == CFNumberGetTypeID()
        && CFNumberGetValue(value, kCFNumberDoubleType, result) && isfinite(*result);
}

static OSStatus configure(pid_t client, CFTypeRef value, unsigned *changes) {
    if (!value || CFGetTypeID(value) != CFDictionaryGetTypeID()) return kAudioHardwareIllegalOperationError;
    CFDictionaryRef config = (CFDictionaryRef)value;
    CFTypeRef enabled = CFDictionaryGetValue(config, CFSTR("active"));
    CFTypeRef name = CFDictionaryGetValue(config, CFSTR("name"));
    CFTypeRef scalar = CFDictionaryGetValue(config, CFSTR("volume"));
    CFTypeRef silence = CFDictionaryGetValue(config, CFSTR("muted"));
    CFTypeRef timeout = CFDictionaryGetValue(config, CFSTR("watchdogSeconds"));
    double level = 0, seconds = 3;
    if (!enabled || CFGetTypeID(enabled) != CFBooleanGetTypeID() ||
        (name && (CFGetTypeID(name) != CFStringGetTypeID() || CFStringGetLength((CFStringRef)name) == 0 ||
                  CFStringGetLength((CFStringRef)name) > 255)) ||
        (scalar && (!number(scalar, &level) || level < 0 || level > 1)) ||
        (silence && CFGetTypeID(silence) != CFBooleanGetTypeID()) ||
        (timeout && !number(timeout, &seconds))) return kAudioHardwareIllegalOperationError;
    if (active() && owner != client) return kAudioDevicePermissionsError;
    bool next = CFBooleanGetValue((CFBooleanRef)enabled);
    if (next && !name && !active()) return kAudioHardwareIllegalOperationError;
    if (name && (!deviceName || !CFEqual(name, deviceName))) {
        CFStringRef replacement = CFStringCreateCopy(NULL, (CFStringRef)name);
        if (!replacement) return kAudioHardwareUnspecifiedError;
        if (deviceName) CFRelease(deviceName);
        deviceName = replacement;
        if (active() && next) *changes |= NameChanged;
    }
    if (scalar && level != volume) {
        volume = level;
        if (active() && next) *changes |= VolumeChanged;
    }
    if (silence) {
        bool nextMuted = CFBooleanGetValue((CFBooleanRef)silence);
        if (nextMuted != muted && active() && next) *changes |= MuteChanged;
        muted = nextMuted;
    }
    bool renewTimer = timeout != NULL || !active();
    if (renewTimer) timeoutSeconds = bounded(seconds, 0.2, 30);
    lastContact = mach_absolute_time();
    if (next != active()) {
        if (next) owner = client;
        setActive(next);
        *changes |= ListChanged;
    }
    if (next && renewTimer && watchdogTimer) {
        uint64_t interval = timeoutSeconds < 1 ? NSEC_PER_SEC / 10 : NSEC_PER_SEC;
        dispatch_source_set_timer(watchdogTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval),
                                  interval, NSEC_PER_SEC / 100);
    }
    return noErr;
}

static CFDictionaryRef statusDictionary(AudioObjectPropertySelector selector) {
    bool config = selector == kRetinaLinkAudioPropertyConfig;
    bool drain = selector == kRetinaLinkAudioPropertyDrainPCM;
    CFNumberRef level = CFNumberCreate(NULL, kCFNumberDoubleType, &volume);
    if (!level) return NULL;
    const void *keys[8] = { CFSTR("active"), CFSTR("running"), CFSTR("volume"), CFSTR("muted") };
    const void *values[8] = {
        active() ? kCFBooleanTrue : kCFBooleanFalse, running() ? kCFBooleanTrue : kCFBooleanFalse,
        level, muted ? kCFBooleanTrue : kCFBooleanFalse
    };
    CFIndex count = 4;
    CFDataRef data = NULL;
    CFNumberRef time = NULL, loss = NULL, timeout = NULL;
    if (config) {
        timeout = CFNumberCreate(NULL, kCFNumberDoubleType, &timeoutSeconds);
        if (timeout) {
            keys[4] = CFSTR("name");
            values[4] = deviceName ? deviceName : CFSTR(RETINALINK_AUDIO_MANUFACTURER);
            keys[5] = CFSTR("watchdogSeconds");
            values[5] = timeout;
            count = 6;
        }
    } else if (drain) {
        uint64_t first = atomic_load_explicit(&readCursor, memory_order_relaxed);
        uint64_t tail = atomic_load_explicit(&writeCursor, memory_order_acquire);
        uint64_t generation = atomic_load_explicit(&lifecycle, memory_order_relaxed);
        int64_t stamp = 0;
        int64_t overflow = atomic_load_explicit(&dropGeneration, memory_order_acquire) == generation
            ? (int64_t)atomic_load_explicit(&droppedFrames, memory_order_relaxed) : 0;
        CFIndex capacity = (CFIndex)((generation & 1) ? (tail - first) * FrameBytes : 0);
        CFMutableDataRef buffer = CFDataCreateMutable(NULL, capacity);
        if (!buffer) { CFRelease(level); return NULL; }
        CFDataSetLength(buffer, capacity);
        uint8_t *pcm = capacity ? CFDataGetMutableBytePtr(buffer) : NULL;
        size_t length = 0;
        for (uint64_t cursor = first; (generation & 1) && cursor < tail; ++cursor) {
            const AudioFrame *frame = &ring[cursor & (Capacity - 1)];
            if (frame->generation != generation) continue;
            if (!length) stamp = (int64_t)frame->timestamp;
            memcpy(pcm + length, frame->pcm, FrameBytes);
            length += FrameBytes;
        }
        atomic_store_explicit(&readCursor, tail, memory_order_release);
        CFDataSetLength(buffer, (CFIndex)length);
        data = buffer;
        time = CFNumberCreate(NULL, kCFNumberSInt64Type, &stamp);
        loss = CFNumberCreate(NULL, kCFNumberSInt64Type, &overflow);
        keys[4] = CFSTR("pcm"); values[4] = data;
        keys[5] = CFSTR("timestampNs"); values[5] = time;
        keys[6] = CFSTR("droppedFrames"); values[6] = loss;
        count = 7;
    }
    CFDictionaryRef result = (!drain || (data && time && loss)) && (!config || timeout)
        ? CFDictionaryCreate(NULL, keys, values, count, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks)
        : NULL;
    if (data) CFRelease(data);
    if (time) CFRelease(time);
    if (loss) CFRelease(loss);
    if (timeout) CFRelease(timeout);
    CFRelease(level);
    return result;
}

static AudioClassID objectClass(AudioObjectID object) {
    switch (object) {
        case PlugIn: return kAudioPlugInClassID;
        case Device: return kAudioDeviceClassID;
        case Stream: return kAudioStreamClassID;
        case Volume: return kAudioVolumeControlClassID;
        case Mute: return kAudioMuteControlClassID;
        default: return kAudioObjectClassID;
    }
}

static AudioClassID baseClass(AudioObjectID object) {
    switch (object) {
        case Volume: return kAudioLevelControlClassID;
        case Mute: return kAudioBooleanControlClassID;
        default: return kAudioObjectClassID;
    }
}

static OSStatus copyValue(UInt32 capacity, UInt32 *size, void *output, UInt32 length, const void *value) {
    if (output && capacity < length) return kAudioHardwareBadPropertySizeError;
    *size = length;
    if (output && length) memcpy(output, value, length);
    return noErr;
}

#define VALUE(Type, ...) do { const Type value = __VA_ARGS__; \
    return copyValue(capacity, size, output, sizeof(value), &value); } while (0)
#define ARRAY(values, count) return copyValue(capacity, size, output, (UInt32)((count) * sizeof((values)[0])), (values))
#define CF_VALUE(expression) do { \
    if (!output) { *size = sizeof(CFTypeRef); return noErr; } \
    if (capacity < sizeof(CFTypeRef)) return kAudioHardwareBadPropertySizeError; \
    CFTypeRef value = (expression); \
    if (!value) return kAudioHardwareUnspecifiedError; \
    return copyValue(capacity, size, output, sizeof(value), &value); \
} while (0)

// One description of each property drives HasProperty, GetDataSize and GetData.
// Size-only requests never retain objects, drain the ring, or touch the heartbeat.
static OSStatus property(AudioObjectID object, pid_t client, const AudioObjectPropertyAddress *address,
                         UInt32 qualifierSize, const void *qualifier, UInt32 capacity, UInt32 *size, void *output) {
    if (object < PlugIn || object > Mute) return kAudioHardwareBadObjectError;
    bool global = address->mScope == kAudioObjectPropertyScopeGlobal;
    bool out = address->mScope == kAudioObjectPropertyScopeOutput;
    bool in = address->mScope == kAudioObjectPropertyScopeInput;
    if (address->mElement != kAudioObjectPropertyElementMain ||
        (!global && (object != Device || (!out && !in)))) return kAudioHardwareUnknownPropertyError;
    AudioObjectPropertySelector selector = address->mSelector;
    AudioObjectID children[3] = { Stream, Volume, Mute };
    if (global) {
        switch (selector) {
            case kAudioObjectPropertyBaseClass: VALUE(AudioClassID, baseClass(object));
            case kAudioObjectPropertyClass: VALUE(AudioClassID, objectClass(object));
            case kAudioObjectPropertyOwner:
                VALUE(AudioObjectID, object == PlugIn ? kAudioObjectUnknown : object == Device ? PlugIn : Device);
            case kAudioObjectPropertyOwnedObjects: {
                if (object == PlugIn && active()) children[0] = Device;
                size_t count = object == Device ? 3 : object == PlugIn && active() ? 1 : 0;
                if (qualifierSize) {
                    if (!qualifier || qualifierSize % sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    size_t matching = 0;
                    for (size_t i = 0; i < count; ++i) {
                        for (size_t j = 0; j < qualifierSize / sizeof(AudioClassID); ++j) {
                            AudioClassID type;
                            memcpy(&type, (const uint8_t *)qualifier + j * sizeof(type), sizeof(type));
                            if (type == objectClass(children[i]) || type == baseClass(children[i]) ||
                                type == kAudioObjectClassID) {
                                children[matching++] = children[i];
                                break;
                            }
                        }
                    }
                    count = matching;
                }
                ARRAY(children, count);
            }
            case kAudioObjectPropertyName:
                CF_VALUE(CFRetain(object == Device && deviceName ? deviceName : CFSTR(RETINALINK_AUDIO_MANUFACTURER)));
            case kAudioObjectPropertyManufacturer:
                CF_VALUE(CFRetain(CFSTR(RETINALINK_AUDIO_MANUFACTURER)));
            default: break;
        }
    }
    switch (object) {
        case PlugIn:
            switch (selector) {
                case kAudioPlugInPropertyBundleID: CF_VALUE(CFRetain(CFSTR(RETINALINK_AUDIO_BUNDLE_ID)));
                case kAudioPlugInPropertyResourceBundle: CF_VALUE(CFRetain(CFSTR("")));
                case kAudioPlugInPropertyDeviceList: {
                    const AudioObjectID device[] = { Device };
                    ARRAY(device, active() ? 1 : 0);
                }
                case kAudioPlugInPropertyBoxList:
                case kAudioPlugInPropertyClockDeviceList:
                    return copyValue(capacity, size, output, 0, NULL);
                case kAudioPlugInPropertyTranslateUIDToDevice: {
                    CFStringRef uid = NULL;
                    if (qualifier && qualifierSize == sizeof(uid)) memcpy(&uid, qualifier, sizeof(uid));
                    if (output && (!uid || CFGetTypeID(uid) != CFStringGetTypeID()))
                        return kAudioHardwareBadPropertySizeError;
                    VALUE(AudioObjectID, uid && active() && CFEqual(uid, CFSTR(RETINALINK_AUDIO_DEVICE_UID))
                                          ? Device : kAudioObjectUnknown);
                }
                case kAudioObjectPropertyCustomPropertyInfoList: ARRAY(custom, 3);
                case kRetinaLinkAudioPropertyConfig: CF_VALUE(statusDictionary(selector));
                case kRetinaLinkAudioPropertyDrainPCM:
                case kRetinaLinkAudioPropertyHeartbeat:
                    if (output && active()) {
                        if (owner != client) return kAudioDevicePermissionsError;
                        lastContact = mach_absolute_time();
                    }
                    CF_VALUE(statusDictionary(selector));
                default: break;
            }
            break;
        case Device:
            switch (selector) {
                case kAudioDevicePropertyStreams: {
                    const AudioObjectID stream[] = { Stream };
                    ARRAY(stream, in ? 0 : 1);
                }
                case kAudioObjectPropertyControlList: {
                    const AudioObjectID controls[] = { Volume, Mute };
                    ARRAY(controls, in ? 0 : 2);
                }
                case kAudioDevicePropertyStreamConfiguration: {
                    AudioBufferList list = { .mNumberBuffers = in ? 0 : 1,
                        .mBuffers = { { .mNumberChannels = 2, .mDataByteSize = 0, .mData = NULL } } };
                    return copyValue(capacity, size, output,
                                     in ? (UInt32)offsetof(AudioBufferList, mBuffers) : sizeof(list), &list);
                }
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: VALUE(UInt32, !in);
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertySafetyOffset: VALUE(UInt32, 0);
                default: break;
            }
            if (!global) break;
            switch (selector) {
                case kAudioDevicePropertyDeviceUID: CF_VALUE(CFRetain(CFSTR(RETINALINK_AUDIO_DEVICE_UID)));
                case kAudioDevicePropertyModelUID: CF_VALUE(CFRetain(CFSTR("dev.retinalink.audio.virtual-speakers")));
                case kAudioDevicePropertyTransportType: VALUE(UInt32, kAudioDeviceTransportTypeVirtual);
                case kAudioDevicePropertyRelatedDevices: VALUE(AudioObjectID, Device);
                case kAudioDevicePropertyClockDomain:
                case kAudioDevicePropertyIsHidden: VALUE(UInt32, 0);
                case kAudioDevicePropertyDeviceIsAlive: VALUE(UInt32, active());
                case kAudioDevicePropertyDeviceIsRunning:
                case kAudioDevicePropertyDeviceIsRunningSomewhere: VALUE(UInt32, running());
                case kAudioDevicePropertyNominalSampleRate: VALUE(Float64, SampleRate);
                case kAudioDevicePropertyAvailableNominalSampleRates: VALUE(AudioValueRange, { SampleRate, SampleRate });
                case kAudioDevicePropertyZeroTimeStampPeriod: VALUE(UInt32, Capacity);
                default: break;
            }
            break;
        case Stream:
            switch (selector) {
                case kAudioStreamPropertyIsActive: VALUE(UInt32, atomic_load_explicit(&streamActive, memory_order_relaxed));
                case kAudioStreamPropertyDirection:
                case kAudioStreamPropertyLatency: VALUE(UInt32, 0);
                case kAudioStreamPropertyTerminalType: VALUE(UInt32, kAudioStreamTerminalTypeSpeaker);
                case kAudioStreamPropertyStartingChannel: VALUE(UInt32, 1);
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat: VALUE(AudioStreamBasicDescription, stereo);
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats:
                    VALUE(AudioStreamRangedDescription, { stereo, { SampleRate, SampleRate } });
                default: break;
            }
            break;
        case Volume:
        case Mute:
            switch (selector) {
                case kAudioControlPropertyScope: VALUE(AudioObjectPropertyScope, kAudioObjectPropertyScopeOutput);
                case kAudioControlPropertyElement: VALUE(AudioObjectPropertyElement, kAudioObjectPropertyElementMain);
                default: break;
            }
            if (object == Mute) {
                if (selector == kAudioBooleanControlPropertyValue) VALUE(UInt32, muted);
                break;
            }
            switch (selector) {
                case kAudioLevelControlPropertyScalarValue: VALUE(Float32, (Float32)volume);
                case kAudioLevelControlPropertyDecibelValue: VALUE(Float32, (Float32)(volume * 96 - 96));
                case kAudioLevelControlPropertyDecibelRange: VALUE(AudioValueRange, { -96, 0 });
                case kAudioLevelControlPropertyConvertScalarToDecibels:
                case kAudioLevelControlPropertyConvertDecibelsToScalar: {
                    Float32 input = 0;
                    if (output) {
                        if (capacity < sizeof(input)) return kAudioHardwareBadPropertySizeError;
                        // HAL conversion selectors take their input in the output buffer.
                        memcpy(&input, output, sizeof(input));
                        if (!isfinite(input)) return kAudioHardwareIllegalOperationError;
                    }
                    VALUE(Float32, (Float32)(selector == kAudioLevelControlPropertyConvertScalarToDecibels
                        ? bounded(input, 0, 1) * 96 - 96 : (bounded(input, -96, 0) + 96) / 96));
                }
                default: break;
            }
            break;
        default: break;
    }
    return kAudioHardwareUnknownPropertyError;
}

#undef VALUE
#undef ARRAY
#undef CF_VALUE

static bool validDriver(const void *driver) { return driver == &interfacePointer; }

static ULONG addRef(void *driver) {
    if (!validDriver(driver)) return 0;
    return atomic_fetch_add_explicit(&references, 1, memory_order_relaxed) + 1;
}

static ULONG release(void *driver) {
    if (!validDriver(driver)) return 0;
    unsigned count = atomic_load_explicit(&references, memory_order_relaxed);
    while (count && !atomic_compare_exchange_weak_explicit(&references, &count, count - 1,
                                                           memory_order_relaxed, memory_order_relaxed)) {}
    return count ? count - 1 : 0;
}

static HRESULT queryInterface(void *driver, REFIID uuid, LPVOID *out) {
    if (!out) return E_POINTER;
    *out = NULL;
    if (!validDriver(driver)) return E_NOINTERFACE;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, uuid);
    if (!requested) return E_OUTOFMEMORY;
    bool supported = CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(requested);
    if (!supported) return E_NOINTERFACE;
    addRef(driver);
    *out = driver;
    return S_OK;
}

static OSStatus initialize(AudioServerPlugInDriverRef driver, AudioServerPlugInHostRef initialHost) {
    if (!validDriver(driver)) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&control);
    if (host) {
        bool same = initialHost == host;
        pthread_mutex_unlock(&control);
        return same ? noErr : kAudioHardwareIllegalOperationError;
    }
    mach_timebase_info_data_t timebase;
    if (!initialHost || mach_timebase_info(&timebase) != KERN_SUCCESS || !timebase.denom) {
        pthread_mutex_unlock(&control);
        return kAudioHardwareIllegalOperationError;
    }
    timebaseNumer = timebase.numer;
    timebaseDenom = timebase.denom;
    nanosPerTick = (double)timebaseNumer / timebaseDenom;
    atomic_store_explicit(&anchorTicks, mach_absolute_time(), memory_order_relaxed);
    notifications = dispatch_queue_create("dev.retinalink.audio.driver", DISPATCH_QUEUE_SERIAL);
    watchdogTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, notifications);
    if (!watchdogTimer) {
        dispatch_release(notifications);
        notifications = NULL;
        pthread_mutex_unlock(&control);
        return kAudioHardwareUnspecifiedError;
    }
    host = initialHost;
    dispatch_source_set_event_handler_f(watchdogTimer, watchdog);
    dispatch_source_set_timer(watchdogTimer, DISPATCH_TIME_FOREVER, 0, 0);
    dispatch_resume(watchdogTimer);
    // The HAL driver is a singleton loaded for the lifetime of its host.
    pthread_mutex_unlock(&control);
    return noErr;
}

static OSStatus createDevice(AudioServerPlugInDriverRef driver, CFDictionaryRef description,
                             const AudioServerPlugInClientInfo *client, AudioObjectID *out) {
    (void)description; (void)client;
    if (!validDriver(driver)) return kAudioHardwareBadObjectError;
    if (out) *out = kAudioObjectUnknown;
    // Device publication is controlled by the receiver-session lease.
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus destroyDevice(AudioServerPlugInDriverRef driver, AudioObjectID object) {
    return validDriver(driver) && object == Device
        ? kAudioHardwareUnsupportedOperationError : kAudioHardwareBadObjectError;
}

static OSStatus deviceClient(AudioServerPlugInDriverRef driver, AudioObjectID object,
                             const AudioServerPlugInClientInfo *client) {
    (void)client;
    return validDriver(driver) && object == Device ? noErr : kAudioHardwareBadObjectError;
}

static OSStatus configurationChange(AudioServerPlugInDriverRef driver, AudioObjectID object,
                                    UInt64 action, void *info) {
    (void)action; (void)info;
    return validDriver(driver) && object == Device
        ? kAudioHardwareUnsupportedOperationError : kAudioHardwareBadObjectError;
}

static OSStatus get(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                    const AudioObjectPropertyAddress *address, UInt32 qualifierSize,
                    const void *qualifier, UInt32 capacity, UInt32 *size, void *output) {
    if (!validDriver(driver)) return kAudioHardwareBadObjectError;
    if (!address || !size) return kAudioHardwareIllegalOperationError;
    pthread_mutex_lock(&control);
    OSStatus result = property(object, client, address, qualifierSize, qualifier, capacity, size, output);
    pthread_mutex_unlock(&control);
    return result;
}

static Boolean has(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                   const AudioObjectPropertyAddress *address) {
    UInt32 size;
    return get(driver, object, client, address, 0, NULL, 0, &size, NULL) == noErr;
}

static bool writable(AudioObjectID object, AudioObjectPropertySelector selector) {
    switch (object) {
        case PlugIn: return selector == kRetinaLinkAudioPropertyConfig;
        case Stream: return selector == kAudioStreamPropertyIsActive;
        case Volume: return selector == kAudioLevelControlPropertyScalarValue ||
                             selector == kAudioLevelControlPropertyDecibelValue;
        case Mute: return selector == kAudioBooleanControlPropertyValue;
        default: return false;
    }
}

static OSStatus isSettable(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                          const AudioObjectPropertyAddress *address, Boolean *out) {
    if (!out) return kAudioHardwareIllegalOperationError;
    UInt32 size;
    OSStatus result = get(driver, object, client, address, 0, NULL, 0, &size, NULL);
    if (result == noErr) *out = writable(object, address->mSelector);
    return result;
}

static OSStatus getSize(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                        const AudioObjectPropertyAddress *address, UInt32 qualifierSize,
                        const void *qualifier, UInt32 *size) {
    return get(driver, object, client, address, qualifierSize, qualifier, 0, size, NULL);
}

static OSStatus set(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                    const AudioObjectPropertyAddress *address, UInt32 qualifierSize, const void *qualifier,
                    UInt32 size, const void *data) {
    Boolean allowed = false;
    OSStatus result = isSettable(driver, object, client, address, &allowed);
    if (result != noErr) return result;
    if (!allowed || !data || qualifierSize || qualifier) return kAudioHardwareIllegalOperationError;
    unsigned changes = 0;
    pthread_mutex_lock(&control);
    switch (object) {
        case PlugIn: {
            CFTypeRef config;
            if (size != sizeof(config)) { result = kAudioHardwareBadPropertySizeError; break; }
            memcpy(&config, data, sizeof(config));
            // The host passes the calling process ID. Bind a live lease to
            // that process so another app cannot drain its selected audio.
            if (client <= 0) { result = kAudioDevicePermissionsError; break; }
            result = configure(client, config, &changes);
            break;
        }
        case Volume: {
            Float32 scalar;
            if (size != sizeof(scalar)) { result = kAudioHardwareBadPropertySizeError; break; }
            memcpy(&scalar, data, sizeof(scalar));
            if (!active() || !isfinite(scalar)) { result = kAudioHardwareIllegalOperationError; break; }
            double next = address->mSelector == kAudioLevelControlPropertyScalarValue ?
                bounded(scalar, 0, 1) : (bounded(scalar, -96, 0) + 96) / 96;
            if (next != volume) { volume = next; changes |= VolumeChanged; }
            break;
        }
        case Mute:
        case Stream: {
            UInt32 value;
            if (size != sizeof(value)) { result = kAudioHardwareBadPropertySizeError; break; }
            memcpy(&value, data, sizeof(value));
            if (!active() || value > 1) { result = kAudioHardwareIllegalOperationError; break; }
            if (object == Stream) {
                if (atomic_exchange_explicit(&streamActive, value, memory_order_relaxed) != value) changes |= StreamChanged;
            } else if ((value != 0) != muted) { muted = value != 0; changes |= MuteChanged; }
            break;
        }
        default: break;
    }
    pthread_mutex_unlock(&control);
    deliverChanges(changes);
    return result;
}

static OSStatus startIO(AudioServerPlugInDriverRef driver, AudioObjectID object, UInt32 client) {
    (void)client;
    if (!validDriver(driver) || object != Device) return kAudioHardwareBadObjectError;
    if (!active()) return kAudioHardwareNotRunningError;
    if (atomic_fetch_add_explicit(&ioClients, 1, memory_order_acq_rel) == 0) {
        atomic_store_explicit(&anchorTicks, mach_absolute_time(), memory_order_relaxed);
        atomic_fetch_add_explicit(&clockSeed, 1, memory_order_release);
        deliverChanges(RunningChanged);
    }
    return noErr;
}

static OSStatus stopIO(AudioServerPlugInDriverRef driver, AudioObjectID object, UInt32 client) {
    (void)client;
    if (!validDriver(driver) || object != Device) return kAudioHardwareBadObjectError;
    // The host pairs each successful StartIO with a StopIO.
    if (!atomic_load_explicit(&ioClients, memory_order_relaxed)) return kAudioHardwareNotRunningError;
    if (atomic_fetch_sub_explicit(&ioClients, 1, memory_order_acq_rel) == 1) {
        deliverChanges(RunningChanged);
    }
    return noErr;
}

static OSStatus zeroTimestamp(AudioServerPlugInDriverRef driver, AudioObjectID object, UInt32 client,
                              Float64 *sample, UInt64 *ticks, UInt64 *seed) {
    (void)client;
    if (!validDriver(driver) || object != Device) return kAudioHardwareBadObjectError;
    if (!sample || !ticks || !seed) return kAudioHardwareIllegalOperationError;
    *seed = atomic_load_explicit(&clockSeed, memory_order_acquire);
    uint64_t anchor = atomic_load_explicit(&anchorTicks, memory_order_relaxed);
    uint64_t now = mach_absolute_time();
    double periodTicks = (1e9 / SampleRate) * Capacity / nanosPerTick;
    uint64_t periods = now >= anchor ? (uint64_t)((double)(now - anchor) / periodTicks) : 0;
    *sample = (Float64)periods * Capacity;
    *ticks = anchor + (uint64_t)((double)periods * periodTicks);
    return noErr;
}

static OSStatus willIO(AudioServerPlugInDriverRef driver, AudioObjectID object, UInt32 client,
                       UInt32 operation, Boolean *will, Boolean *inPlace) {
    (void)client;
    if (!validDriver(driver) || object != Device) return kAudioHardwareBadObjectError;
    if (will) *will = operation == kAudioServerPlugInIOOperationWriteMix;
    if (inPlace) *inPlace = operation == kAudioServerPlugInIOOperationWriteMix;
    return noErr;
}

static OSStatus ioBoundary(AudioServerPlugInDriverRef driver, AudioObjectID object, UInt32 client,
                           UInt32 operation, UInt32 count, const AudioServerPlugInIOCycleInfo *cycle) {
    (void)client; (void)operation; (void)count; (void)cycle;
    return validDriver(driver) && object == Device ? noErr : kAudioHardwareBadObjectError;
}

static void quantize(float input, uint8_t *output) {
    int sample = isfinite(input) ? (int)roundf(fminf(1, fmaxf(-1, input)) * 32768) : 0;
    if (sample > INT16_MAX) sample = INT16_MAX;
    uint16_t bits = (uint16_t)sample;
    output[0] = (uint8_t)bits;
    output[1] = (uint8_t)(bits >> 8);
}

static OSStatus writeMix(AudioServerPlugInDriverRef driver, AudioObjectID object, AudioObjectID stream,
                         UInt32 client, UInt32 operation, UInt32 count, const AudioServerPlugInIOCycleInfo *cycle,
                         void *mainBuffer, void *secondaryBuffer) {
    (void)client; (void)secondaryBuffer;
    if (!validDriver(driver) || object != Device || stream != Stream) return kAudioHardwareBadObjectError;
    if (operation != kAudioServerPlugInIOOperationWriteMix) return kAudioHardwareUnsupportedOperationError;
    if (!mainBuffer) return kAudioHardwareIllegalOperationError;
    uint64_t generation = atomic_load_explicit(&lifecycle, memory_order_acquire);
    if (!(generation & 1) || !atomic_load_explicit(&streamActive, memory_order_relaxed)) return noErr;
    uint64_t head = atomic_load_explicit(&readCursor, memory_order_acquire);
    uint64_t tail = atomic_load_explicit(&writeCursor, memory_order_relaxed);
    size_t available = Capacity - (size_t)(tail - head);
    size_t fitting = count < available ? count : available;
    const float *pcm = mainBuffer;
    uint64_t stamp = cycle && (cycle->mOutputTime.mFlags & kAudioTimeStampHostTimeValid)
        ? cycle->mOutputTime.mHostTime : mach_absolute_time();
    uint64_t nanos = (stamp / timebaseDenom) * timebaseNumer + (stamp % timebaseDenom) * timebaseNumer / timebaseDenom;
    for (size_t i = 0; i < fitting; ++i) {
        AudioFrame *frame = &ring[(tail + i) & (Capacity - 1)];
        frame->generation = generation;
        frame->timestamp = nanos + (uint64_t)i * 1000000000 / SampleRate;
        quantize(pcm[i * 2], frame->pcm);
        quantize(pcm[i * 2 + 1], frame->pcm + 2);
    }
    atomic_store_explicit(&writeCursor, tail + fitting, memory_order_release);
    if (fitting < count) {
        if (atomic_load_explicit(&dropGeneration, memory_order_relaxed) != generation) {
            atomic_store_explicit(&droppedFrames, count - fitting, memory_order_relaxed);
            atomic_store_explicit(&dropGeneration, generation, memory_order_release);
        } else {
            atomic_fetch_add_explicit(&droppedFrames, count - fitting, memory_order_relaxed);
        }
    }
    return noErr;
}

static AudioServerPlugInDriverInterface driverInterface = {
    .QueryInterface = queryInterface, .AddRef = addRef, .Release = release,
    .Initialize = initialize, .CreateDevice = createDevice, .DestroyDevice = destroyDevice,
    .AddDeviceClient = deviceClient, .RemoveDeviceClient = deviceClient,
    .PerformDeviceConfigurationChange = configurationChange, .AbortDeviceConfigurationChange = configurationChange,
    .HasProperty = has, .IsPropertySettable = isSettable, .GetPropertyDataSize = getSize,
    .GetPropertyData = get, .SetPropertyData = set,
    .StartIO = startIO, .StopIO = stopIO, .GetZeroTimeStamp = zeroTimestamp, .WillDoIOOperation = willIO,
    .BeginIOOperation = ioBoundary, .DoIOOperation = writeMix, .EndIOOperation = ioBoundary
};

void *RetinaLinkAudioPlugInFactory(CFAllocatorRef allocator, CFUUIDRef requestedType) {
    (void)allocator;
    if (!requestedType || !CFEqual(requestedType, kAudioServerPlugInTypeUUID)) return NULL;
    addRef(&interfacePointer);
    return &interfacePointer;
}
