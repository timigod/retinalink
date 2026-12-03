#ifndef RETINALINK_AUDIO_DRIVER_H
#define RETINALINK_AUDIO_DRIVER_H

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>

#define RETINALINK_AUDIO_FACTORY_UUID "7E9A4B2C-3F61-4D8E-9A1B-5C8D2E4F6A01"
#define RETINALINK_AUDIO_DEVICE_UID "dev.retinalink.audio.output"
#define RETINALINK_AUDIO_MANUFACTURER "RetinaLink"

enum {
    kRetinaLinkAudioPropertyConfig = 0x524C6366,     /* 'RLcf' */
    kRetinaLinkAudioPropertyDrainPCM = 0x524C6472,   /* 'RLdr' */
    kRetinaLinkAudioPropertyHeartbeat = 0x524C6862   /* 'RLhb' */
};

__attribute__((visibility("default")))
void* RetinaLinkAudioPlugInFactory(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID);

#endif
