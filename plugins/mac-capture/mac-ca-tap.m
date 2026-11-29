#include "mac-ca-tap.h"

#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>

#include <unistd.h>

bool mac_ca_tap_supported(void)
{
    if (@available(macOS 14.2, *))
        return true;
    return false;
}

bool mac_ca_tap_host_has_usage_description(void)
{
    @autoreleasepool {
        NSString *description = [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSAudioCaptureUsageDescription"];
        return [description isKindOfClass:NSString.class] && description.length > 0;
    }
}

static AudioObjectPropertyAddress global_address(AudioObjectPropertySelector selector)
{
    return (AudioObjectPropertyAddress) {selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
}

NSArray<NSNumber *> *mac_ca_tap_processes(void)
{
    AudioObjectPropertyAddress address = global_address(kAudioHardwarePropertyProcessObjectList);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &address, 0, NULL, &size) != noErr)
        return nil;
    if (!size)
        return @[];

    NSMutableData *buffer = [NSMutableData dataWithLength:size];
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, buffer.mutableBytes) != noErr)
        return nil;

    NSMutableArray *result = [NSMutableArray array];
    const AudioObjectID *processes = buffer.bytes;
    for (UInt32 i = 0; i < size / sizeof(*processes); i++)
        [result addObject:@(processes[i])];
    return result;
}

AudioObjectID mac_ca_tap_process_id(pid_t pid)
{
    AudioObjectPropertyAddress address = global_address(kAudioHardwarePropertyTranslatePIDToProcessObject);
    AudioObjectID process = kAudioObjectUnknown;
    UInt32 size = sizeof(process);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, sizeof(pid), &pid, &size, &process) != noErr)
        return kAudioObjectUnknown;
    return process;
}

pid_t mac_ca_tap_pid(AudioObjectID process)
{
    AudioObjectPropertyAddress address = global_address(kAudioProcessPropertyPID);
    pid_t pid = 0;
    UInt32 size = sizeof(pid);
    if (AudioObjectGetPropertyData(process, &address, 0, NULL, &size, &pid) != noErr)
        return 0;
    return pid;
}

NSString *mac_ca_tap_bundle_id(AudioObjectID process)
{
    AudioObjectPropertyAddress address = global_address(kAudioProcessPropertyBundleID);
    CFStringRef bundle = NULL;
    UInt32 size = sizeof(bundle);
    if (AudioObjectGetPropertyData(process, &address, 0, NULL, &size, &bundle) != noErr)
        return nil;
    return [(NSString *) bundle autorelease];
}

bool mac_ca_tap_process_is_playing(AudioObjectID process)
{
    AudioObjectPropertyAddress address = global_address(kAudioProcessPropertyIsRunningOutput);
    UInt32 running = 0;
    UInt32 size = sizeof(running);
    return AudioObjectGetPropertyData(process, &address, 0, NULL, &size, &running) == noErr && running != 0;
}

void mac_ca_tap_destroy(struct mac_ca_tap *tap)
{
    if (@available(macOS 14.2, *)) {
        if (tap->device != kAudioObjectUnknown)
            AudioHardwareDestroyAggregateDevice(tap->device);
        if (tap->id != kAudioObjectUnknown)
            AudioHardwareDestroyProcessTap(tap->id);
    }
    *tap = (struct mac_ca_tap) {0};
}

API_AVAILABLE(macos(14.2))
static bool create_tap(struct mac_ca_tap *tap, CATapDescription *description)
{
    if (!description)
        return false;
    if (!mac_ca_tap_host_has_usage_description()) {
        blog(LOG_WARNING, "[mac-capture] CoreAudio Tap requires NSAudioCaptureUsageDescription in the host bundle");
        return false;
    }

    description.name = @"OBS Audio Process Tap";
    description.UUID = NSUUID.UUID;
    description.privateTap = YES;

    OSStatus status = AudioHardwareCreateProcessTap(description, &tap->id);
    if (status != noErr) {
        blog(LOG_WARNING, "[mac-capture] AudioHardwareCreateProcessTap failed: %d", (int) status);
        mac_ca_tap_destroy(tap);
        return false;
    }

    NSDictionary *composition = @{
        @kAudioAggregateDeviceNameKey: @"OBS Audio Process Tap",
        @kAudioAggregateDeviceUIDKey: [@OBS_AUDIO_TAP_DEVICE_UID_PREFIX stringByAppendingString:NSUUID.UUID.UUIDString],
        @kAudioAggregateDeviceIsPrivateKey: @YES,
        @kAudioAggregateDeviceTapAutoStartKey: @YES,
        @kAudioAggregateDeviceTapListKey: @[
            @{
                @kAudioSubTapUIDKey: description.UUID.UUIDString,
                @kAudioSubTapDriftCompensationKey: @YES,
            },
        ],
    };

    status = AudioHardwareCreateAggregateDevice((CFDictionaryRef) composition, &tap->device);
    if (status != noErr) {
        blog(LOG_WARNING, "[mac-capture] AudioHardwareCreateAggregateDevice failed: %d", (int) status);
        mac_ca_tap_destroy(tap);
        return false;
    }
    blog(LOG_INFO, "[mac-capture] Created CoreAudio Process Tap and private capture device");
    return true;
}

bool mac_ca_tap_create_desktop(struct mac_ca_tap *tap, const char *device_uid)
{
    if (@available(macOS 14.2, *)) {
        @autoreleasepool {
            AudioObjectID self = mac_ca_tap_process_id(getpid());
            NSArray *excluded = self != kAudioObjectUnknown ? @[@(self)] : @[];
            NSString *uid = device_uid ? [NSString stringWithUTF8String:device_uid] : nil;
            CATapDescription *description =
                uid ? [[CATapDescription alloc] initExcludingProcesses:excluded andDeviceUID:uid withStream:0]
                    : [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:excluded];
            description.muteBehavior = CATapUnmuted;
            bool result = create_tap(tap, description);
            [description release];
            return result;
        }
    }
    return false;
}

bool mac_ca_tap_create_application(struct mac_ca_tap *tap, NSArray<NSNumber *> *processes, bool exclude, bool mute)
{
    CATapDescription *description = exclude
        ? [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:processes]
        : [[CATapDescription alloc] initStereoMixdownOfProcesses:processes];
    description.muteBehavior = mute ? CATapMutedWhenTapped : CATapUnmuted;
    bool result = create_tap(tap, description);
    [description release];
    return result;
}
