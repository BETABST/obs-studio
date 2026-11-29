#pragma once

#include <CoreAudio/CoreAudio.h>
#include <obs.h>
#include <dispatch/dispatch.h>

#define OBS_AUDIO_TAP_DEVICE_UID_PREFIX "org.obsproject.audio-tap."

struct mac_ca_tap {
	AudioObjectID id;
	AudioDeviceID device;
	dispatch_source_t exclusion_timer;
	dispatch_queue_t exclusion_queue;
};

bool mac_ca_tap_supported(void);
bool mac_ca_get_default_output_format(AudioDeviceID *device, Float64 *sample_rate);
bool mac_ca_tap_host_has_usage_description(void);
bool mac_ca_tap_create_desktop(struct mac_ca_tap *tap, const char *device_uid);
void mac_ca_tap_destroy(struct mac_ca_tap *tap);

/* Takes ownership of tap, including on failure. */
void *coreaudio_tap_input_create(obs_source_t *source, struct mac_ca_tap *tap);
void coreaudio_tap_input_destroy(void *data);

#ifdef __OBJC__
#import <Foundation/Foundation.h>

API_AVAILABLE(macos(14.2)) NSArray<NSNumber *> *mac_ca_tap_processes(void);
API_AVAILABLE(macos(14.2)) AudioObjectID mac_ca_tap_process_id(pid_t pid);
API_AVAILABLE(macos(14.2)) pid_t mac_ca_tap_pid(AudioObjectID process);
API_AVAILABLE(macos(14.2)) NSString *mac_ca_tap_bundle_id(AudioObjectID process);
API_AVAILABLE(macos(14.2)) bool mac_ca_tap_process_is_playing(AudioObjectID process);
API_AVAILABLE(macos(14.2))
bool mac_ca_tap_create_application(struct mac_ca_tap *tap, NSArray<NSNumber *> *processes, bool exclude, bool mute);
#endif
